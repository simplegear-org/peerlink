// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:ui';
import 'package:flutter/services.dart';
import '../../core/platform/ios_shared_storage_access.dart';
import '../../core/messaging/inbound_execution.dart';
import '../composition/ios_nse_relay_catchup_composition.dart';
import '../composition/shared_storage_composition.dart';
import 'ios_nse_cancellation_bridge.dart';
import 'ios_nse_diagnostic_bridge.dart';

Future<void> main(List<String> args) => peerlinkNseProbe(args);

/// Isolated shared admission. An additional build-only gate may run Relay
/// catch-up on the synthetic profile. No APNs-selected root or production data.
@pragma('vm:entry-point')
Future<void> peerlinkNseProbe(List<String> args) async {
  var passed = false;
  final cancellation = InboundCancellation();
  final detach = bindNseCancellation(cancellation);
  final deadline = DateTime.now().add(const Duration(seconds: 18));
  final execution = InboundExecution(
    diagnostic: await takeNseDiagnostics(),
    deadline: deadline,
    cancellation: cancellation,
  );
  try {
    if (!const bool.fromEnvironment('NSE_SHARED_STORAGE_FIXTURE')) {
      throw StateError('Shared fixture disabled');
    }
    if (const bool.fromEnvironment('NSE_RELAY_CATCHUP_FIXTURE')) {
      final result = await IosNseRelayCatchupComposition.withSharedStorage(
        access: IosSharedStorageAccess(),
        execution: execution,
        notify: (notification) async {
          execution.check();
          final projection = notification.presentation;
          if (projection == null) return;
          const codec = StandardMethodCodec();
          final reply = Completer<void>();
          PlatformDispatcher.instance.sendPlatformMessage(
            'org.simplegear.peerlinkapp/nse_probe',
            codec.encodeMethodCall(
              MethodCall('presentation', {
                'title': projection.title,
                'body': projection.body,
              }),
            ),
            (_) => reply.complete(),
          );
          await execution.wait(() => reply.future);
        },
      );
      passed = result.status == InboundRunStatus.completed;
    } else {
      passed = await SharedStorageComposition.withInbound(
        access: IosSharedStorageAccess(),
        settingsKeys: ['peerlink.shared_fixture.ready.v1'],
        groupIds: ['group:shared-fixture'],
        run: (scope) async =>
            scope.identity.nodeId.isNotEmpty &&
            scope.storage.getSettings().get(
                  'peerlink.shared_fixture.ready.v1',
                ) ==
                true,
      );
    }
  } catch (_) {
    passed = false;
  } finally {
    await takeNseDiagnostics();
    detach();
  }
  const codec = StandardMethodCodec();
  final reply = Completer<void>();
  PlatformDispatcher.instance.sendPlatformMessage(
    'org.simplegear.peerlinkapp/nse_probe',
    codec.encodeMethodCall(
      MethodCall('complete', {
        'passed': passed,
        'failure': passed ? 'none' : 'workload',
        'workload': 'shared_storage',
        'diagnostics': execution.diagnostics
            .map((reason) => reason.name)
            .toList(),
      }),
    ),
    (_) => reply.complete(),
  );
  await reply.future.timeout(const Duration(seconds: 1));
}
