// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:io';
import 'dart:ui';
import 'package:flutter/services.dart' show MethodCall, StandardMethodCodec;
import '../composition/ios_nse_real_workload_composition.dart';
import '../../core/messaging/inbound_execution.dart';
import 'ios_nse_cancellation_bridge.dart';
export 'ios_nse_cancellation_bridge.dart' show bindNseCancellation;

Future<void> main(List<String> arguments) => peerlinkNseProbe(arguments);

/// Build-selected diagnostic root. APNs cannot select workload or storage root.
@pragma('vm:entry-point')
Future<void> peerlinkNseProbe(List<String> arguments) async {
  const selected = String.fromEnvironment('NSE_REAL_WORKLOAD');
  const recoverable = bool.fromEnvironment('NSE_RECOVERABLE_FIXTURE');
  const hold = String.fromEnvironment('NSE_LIFECYCLE_HOLD');
  const activeExpiry = bool.fromEnvironment('NSE_ACTIVE_EXPIRY');
  final cancellation = InboundCancellation();
  final detachCancellation = bindNseCancellation(cancellation);
  var passed = false;
  try {
    final workload = NseWorkload.values.byName(selected.toLowerCase());
    if (arguments.length != 1 || !Directory(arguments.single).isAbsolute) {
      throw StateError('Native temporary root required');
    }
    await runNseRealWorkload(
      Directory(arguments.single),
      workload,
      preparedRoot: recoverable ? Directory(arguments.single) : null,
      cancellation: cancellation,
      present: recoverable
          ? (projection) => _send('presentation', {
              'title': projection.title,
              'body': projection.body,
            })
          : null,
      executionBudget: activeExpiry && recoverable
          ? const Duration(seconds: 90)
          : const Duration(seconds: 18),
      checkpoint: (phase) async {
        await _send('checkpoint', {'phase': phase.name});
        if (phase.name == hold) {
          // A build-only checkpoint; native admits a single persistent hold per
          // prepared fixture. APNs cannot select the mode or stage.
          await Future.any<void>([
            _send('pause', {
              'phase': phase.name,
            }, timeout: const Duration(seconds: 90)),
            cancellation.whenCancelled,
          ]);
        }
      },
    );
    passed = !cancellation.isCancelled;
  } catch (_) {
    // No exception, plaintext, identity or key crosses the diagnostic bridge.
    passed = false;
  }
  try {
    await _send('complete', {
      'passed': passed,
      'failure': passed ? 'none' : 'workload',
      'workload': selected,
      'fixtureMode': recoverable ? 'NSE_RECEIVING_ONLY_V1' : 'in-process',
    });
  } catch (_) {
    // Native deadline/original-content completion remains authoritative.
  } finally {
    detachCancellation();
  }
}

Future<void> _send(
  String method,
  Map<String, Object> arguments, {
  Duration timeout = const Duration(seconds: 1),
}) {
  const codec = StandardMethodCodec();
  final reply = Completer<void>();
  PlatformDispatcher.instance.sendPlatformMessage(
    'org.simplegear.peerlinkapp/nse_probe',
    codec.encodeMethodCall(MethodCall(method, arguments)),
    (data) {
      try {
        if (data == null) throw StateError('Bridge unavailable');
        codec.decodeEnvelope(data);
        reply.complete();
      } catch (_) {
        reply.completeError(StateError('Bridge rejected'));
      }
    },
  );
  return reply.future.timeout(timeout);
}
