// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:ui';
import 'package:flutter/services.dart';
import '../../core/messaging/inbound_execution.dart';
import '../../core/platform/ios_shared_storage_access.dart';
import '../../core/runtime/app_file_logger.dart';
import '../../core/runtime/canonical_storage_migration.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../composition/ios_nse_admission_composition.dart';
import 'ios_nse_cancellation_bridge.dart';
import 'ios_nse_diagnostic_bridge.dart';
import 'ios_nse_result_bridge.dart';

Future<void> main(List<String> args) => peerlinkNseProbe(args);

@pragma('vm:entry-point')
Future<void> peerlinkNseProbe(List<String> args) async {
  final watch = Stopwatch()..start();
  final cancellation = InboundCancellation();
  final detach = bindNseCancellation(cancellation);
  var passed = false;
  var reason = DiagnosticReason.invalidConfiguration;
  try {
    if (!const bool.fromEnvironment('PEERLINK_NSE_PRODUCTION_ADMISSION') ||
        !const bool.fromEnvironment('PEERLINK_PRODUCTION_SHARED_STORAGE')) {
      throw CanonicalRelocationFailure(DiagnosticReason.invalidConfiguration);
    }
    // Existing logger owner defers file writes until the shared root is bound.
    final result = await AppFileLogger.instance.withFileWritesSuspended(
      () async {
        final nativeContext = await takeNseDiagnostics(
          timeout: const Duration(milliseconds: 500),
        );
        if (nativeContext == null) {
          throw CanonicalRelocationFailure(
            DiagnosticReason.nativeRuntimeUnavailable,
          );
        }
        final context = nativeContext.forProcess(DiagnosticProcessRole.nse);
        return runNseProductionAdmission(
          access: IosSharedStorageAccess(
            existingExclusive: true,
            diagnostic: context,
          ),
          context: context,
          check: () {
            if (cancellation.isCancelled ||
                watch.elapsed >= const Duration(seconds: 18)) {
              throw CanonicalRelocationFailure(DiagnosticReason.nseExpiration);
            }
          },
          bindLog: AppFileLogger.instance.bindSharedRoot,
          unbindLog: AppFileLogger.instance.unbindSharedRoot,
        );
      },
    );
    passed = result.passed;
    reason = result.reason;
  } catch (error) {
    // Typed operation failures are emitted at their existing owner; no raw error.
    passed = false;
    reason = classifyDiagnosticError(error);
  } finally {
    detach();
  }
  await deliverNseProbeResult(
    passed,
    passed ? 'none' : 'workload',
    send: (passed, failure) {
      const codec = StandardMethodCodec();
      final reply = Completer<void>();
      PlatformDispatcher.instance.sendPlatformMessage(
        'org.simplegear.peerlinkapp/nse_probe',
        codec.encodeMethodCall(
          MethodCall('complete', {
            'passed': passed,
            'failure': failure,
            'workload': 'production_admission',
            'reason': reason.name,
          }),
        ),
        (data) {
          try {
            if (data == null) {
              throw StateError('NSE admission bridge unavailable');
            }
            codec.decodeEnvelope(data);
            reply.complete();
          } catch (_) {
            reply.completeError(StateError('NSE admission bridge failed'));
          }
        },
      );
      return reply.future;
    },
  );
}
