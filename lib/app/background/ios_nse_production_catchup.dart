// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:ui';
import 'package:flutter/services.dart';
import '../../core/messaging/inbound_execution.dart';
import '../../core/platform/ios_shared_storage_access.dart';
import '../../core/platform/ios_nse_media_temporary.dart';
import '../../core/runtime/app_file_logger.dart';
import '../../core/runtime/canonical_storage_migration.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../composition/ios_nse_production_catchup_composition.dart';
import '../../features/chat/application/bounded_group_text_restore.dart';
import 'ios_nse_cancellation_bridge.dart';
import 'ios_nse_diagnostic_bridge.dart';
import 'ios_nse_result_bridge.dart';
import 'ios_nse_notification_hint_bridge.dart';

Future<void> main(List<String> args) => peerlinkNseProbe(args);

// APNs supplies neither a root nor credentials nor a selectable workflow.
@pragma('vm:entry-point')
Future<void> peerlinkNseProbe(List<String> args) async {
  final deadline = DateTime.now().add(const Duration(seconds: 18));
  final cancellation = InboundCancellation();
  final detach = bindNseCancellation(cancellation);
  var reason = DiagnosticReason.invalidConfiguration;
  int? badge;
  ({String title, String body})? verifiedPresentation;
  try {
    if (!const bool.fromEnvironment('PEERLINK_NSE_PRODUCTION_CATCHUP') ||
        !const bool.fromEnvironment('PEERLINK_PRODUCTION_SHARED_STORAGE')) {
      throw CanonicalRelocationFailure(DiagnosticReason.invalidConfiguration);
    }
    final result = await AppFileLogger.instance.withFileWritesSuspended(
      () async {
        final context = await takeNseDiagnostics(
          timeout: const Duration(milliseconds: 500),
        );
        if (context == null) {
          throw CanonicalRelocationFailure(
            DiagnosticReason.nativeRuntimeUnavailable,
          );
        }
        final execution = InboundExecution(
          diagnostic: context,
          deadline: deadline,
          cancellation: cancellation,
          limits: const InboundLimits(
            maxBlobBytes: BoundedGroupTextRestore.maxCipherBytes,
          ),
        );
        final target = await takeNseNotificationHint();
        if (target == null) {
          // Preserve the existing early fallback: never start Relay catch-up
          // solely to refresh the icon for a hintless/control notification.
          throw CanonicalRelocationFailure(
            DiagnosticReason.notificationTargetUnavailable,
          );
        }
        return runNseProductionCatchup(
          onBadge: (value) {
            execution.check();
            badge = value;
            execution.diagnostic.event(
              DiagnosticEventCode.notificationPresentation,
              DiagnosticComponent.nse,
              DiagnosticStage.dispatch,
              DiagnosticResult.success,
              checkpoint: DiagnosticCheckpoint.badgeBridge,
            );
          },
          notificationTarget: target,
          access: IosSharedStorageAccess(diagnostic: execution.diagnostic),
          execution: execution,
          notify: (notification) async {
            final projection = notification.presentation;
            if (projection == null) return;
            execution.check();
            // Only the verified exact target can reach the terminal reply.
            // Keep this ephemeral; do not write text to logs or storage.
            verifiedPresentation = (title: projection.title, body: projection.body);
          },
          bindLog: AppFileLogger.instance.bindSharedRoot,
          unbindLog: AppFileLogger.instance.unbindSharedRoot,
          prepareMediaTemporary: () {
            execution.check();
            return existingNseMediaTemporary(args);
          },
        );
      },
    );
    reason = result.reason;
  } catch (error) {
    reason = classifyDiagnosticError(error);
  } finally {
    detach();
  }
  final passed = reason == DiagnosticReason.none;
  // Deadline/cancellation always invalidate a previously computed snapshot.
  if (cancellation.isCancelled ||
      !DateTime.now().isBefore(deadline) ||
      (!passed &&
          reason != DiagnosticReason.retryRequired &&
          reason != DiagnosticReason.relayUnavailable)) {
    badge = null;
    verifiedPresentation = null;
  }
  await deliverNseProbeResult(
    passed,
    passed ? 'none' : 'workload',
    send: (passed, failure) => _send('complete', {
      'passed': passed,
      'failure': failure,
      'workload': 'production_catchup',
      'reason': reason.name,
      if (badge != null) 'badge': badge!,
      if (verifiedPresentation case final projection?)
        'presentation': {'title': projection.title, 'body': projection.body},
    }),
  );
}

Future<void> _send(String method, Map<String, Object> arguments) {
  const codec = StandardMethodCodec();
  final reply = Completer<void>();
  PlatformDispatcher.instance.sendPlatformMessage(
    'org.simplegear.peerlinkapp/nse_probe',
    codec.encodeMethodCall(MethodCall(method, arguments)),
    (data) {
      try {
        if (data == null) throw StateError('NSE bridge unavailable');
        codec.decodeEnvelope(data);
        reply.complete();
      } catch (_) {
        reply.completeError(StateError('NSE bridge failed'));
      }
    },
  );
  return reply.future;
}
