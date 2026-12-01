import 'dart:io';
import 'package:test/test.dart';

import 'architecture_test_utils.dart';

void main() {
  test('UI and features do not import concrete infrastructure selectors', () {
    const forbidden = <String>{
      'lib/core/relay/http_relay_client.dart',
      'lib/core/relay/relay_http_server_pool.dart',
      'lib/core/runtime/bootstrap_servers_service.dart',
      'lib/core/runtime/infrastructure_routing_service.dart',
      'lib/core/runtime/push_servers_service.dart',
      'lib/core/runtime/relay_servers_service.dart',
      'lib/core/runtime/server_availability_service.dart',
      'lib/core/runtime/turn_servers_service.dart',
    };
    final violations = dartSourcesUnder(const ['lib/features', 'lib/ui'])
        .expand((source) => source.imports())
        .where((entry) => forbidden.contains(entry.resolvePeerlinkPath()))
        .map((entry) => entry.location)
        .toList(growable: false);

    expect(
      violations,
      isEmpty,
      reason:
          'Feature and UI layers must use capability APIs, not infrastructure '
          'endpoint selectors.',
    );
  });

  test('PushEventService does not read persisted Push configuration', () {
    final source = dartSourcesUnder(const ['lib/core/push']).singleWhere(
      (source) => source.path == 'lib/core/push/push_event_service.dart',
    );

    expect(source.content, isNot(contains("'push_servers'")));
    expect(source.content, isNot(contains("'push_server_url'")));
    expect(source.content, isNot(contains('settingsBox')));
    expect(source.content, contains('_routedPushBaseUris?.call()'));
  });

  test('HttpRelayClient is composed only by the runtime graph', () {
    expect(
      constructorCallCounts(
        dartSourcesUnder(const ['lib']).where(
          (source) => source.path != 'lib/core/relay/http_relay_client.dart',
        ),
        'HttpRelayClient',
      ),
      equals(const {
        'lib/app/composition/ios_nse_real_workload_composition.dart': 1,
        // Build-selected NSE graph uses the existing HTTP protocol owner.
        'lib/app/composition/ios_nse_relay_catchup_composition.dart': 1,
        'lib/app/composition/headless_call_notification_action_composition.dart':
            1,
        'lib/app/composition/headless_message_runtime.dart': 1,
        'lib/core/runtime/network_dependencies.dart': 1,
      }),
      reason:
          'UI and application code must not receive a concrete relay server '
          'list or construct the write client.',
    );
  });

  test('outbound Push relay hints originate from write receipts', () {
    final direct = dartSourcesUnder(const ['lib/features/chat/application'])
        .singleWhere(
          (source) =>
              source.path ==
              'lib/features/chat/application/chat_direct_outbound_handler.dart',
        );
    final group = dartSourcesUnder(const ['lib/features/chat/application'])
        .singleWhere(
          (source) =>
              source.path ==
              'lib/features/chat/application/chat_group_outbound_handler.dart',
        );
    final node = dartSourcesUnder(const [
      'lib/core/node',
    ]).singleWhere((source) => source.path == 'lib/core/node/mesh_node.dart');

    expect(direct.content, contains('relayServers: receipt.relayServers'));
    expect(group.content, contains('relayServers: receipt.relayServers'));
    expect(node.content, isNot(contains('_relayServers.first.trim()')));
    expect(node.content, contains('successfulRelayEndpoints'));
  });

  test('Android notification decline fallback uses explicit durable lease', () {
    final job = File(
      'plugins/peerlink_message_notifications/android/src/main/java/'
      'org/simplegear/peerlink_message_notifications/PeerlinkCallDeclineJob.java',
    ).readAsStringSync();
    final receiver = File(
      'plugins/peerlink_message_notifications/android/src/main/java/'
      'org/simplegear/peerlink_message_notifications/PeerlinkCallDeclineReceiver.java',
    ).readAsStringSync();

    expect(job, contains('STATE_FOREGROUND_CLAIMED'));
    expect(job, contains('claimForeground'));
    expect(job, contains('releaseForeground'));
    expect(job, contains('normalizeExpiredLease'));
    expect(
      job,
      contains(
        'new org.simplegear.peerlink_storage_protection.PeerlinkStorageProtectionPlugin()',
      ),
    );
    expect(
      job,
      isNot(
        contains(
          'if (PeerlinkMessageNotificationsPlugin.hasDeclineListener()) {',
        ),
      ),
      reason:
          'Job ownership must be driven by the durable lease, not by merely '
          'having a Dart listener.',
    );
    expect(receiver, contains('claimForeground(context, callId)'));
    expect(receiver, contains('releaseForeground(context, callId)'));
  });

  test('notification call reject uses deterministic operation ID', () {
    final sender = File(
      'lib/features/calls/infrastructure/'
      'relay_call_notification_control_sender.dart',
    ).readAsStringSync();

    expect(sender, contains('Uri.encodeComponent(normalizedPeerId)'));
    expect(sender, contains('Uri.encodeComponent(normalizedCallId)'));
    expect(sender, contains('messageId: message.id'));
    expect(
      sender,
      isNot(contains('DateTime.now().microsecondsSinceEpoch')),
      reason:
          'Retrying the same notification decline must reuse one reliable '
          'message/envelope ID.',
    );
  });

  test(
    'notification decline recovery is durable and reuses messaging owners',
    () {
      final repository = File(
        'lib/features/calls/infrastructure/call_log_repository.dart',
      ).readAsStringSync();
      final headless = File(
        'lib/app/composition/headless_message_runtime.dart',
      ).readAsStringSync();
      final foreground = File(
        'lib/core/runtime/network_dependencies.dart',
      ).readAsStringSync();

      expect(repository, contains('notification_decline_pending_v1'));
      expect(repository, contains('loadPendingNotificationDeclines'));
      expect(headless, contains('.recoverPending()'));
      expect(foreground, contains('recoverPendingCallDeclines'));
      expect(headless, contains('ownsMessaging: false'));
      expect(foreground, contains('ownsMessaging: false'));
    },
  );

  test(
    'call decline Job messaging runtime is exclusive with foreground graph',
    () {
      final plugin = File(
        'plugins/peerlink_message_notifications/android/src/main/java/'
        'org/simplegear/peerlink_message_notifications/'
        'PeerlinkMessageNotificationsPlugin.java',
      ).readAsStringSync();
      final job = File(
        'plugins/peerlink_message_notifications/android/src/main/java/'
        'org/simplegear/peerlink_message_notifications/PeerlinkCallDeclineJob.java',
      ).readAsStringSync();
      final main = File('lib/main.dart').readAsStringSync();

      expect(plugin, contains('tryAcquireForegroundMessagingRuntime'));
      expect(plugin, contains('tryAcquireCallDeclineJobMessagingRuntime'));
      expect(plugin, contains('releaseCallDeclineJobMessagingRuntime'));
      expect(plugin, contains('handoffPendingToForeground(appContext)'));
      expect(plugin, contains('NativeActionWork.submit('));

      final jobLease = job.indexOf('tryAcquireCallDeclineJobMessagingRuntime');
      final jobEngine = job.indexOf('new FlutterEngine');
      expect(jobLease, greaterThanOrEqualTo(0));
      expect(jobEngine, greaterThan(jobLease));

      final foregroundLease = main.indexOf(
        '_acquireAndroidForegroundMessagingRuntimeLease()',
      );
      final foregroundCreate = main.indexOf('_runtimeBinding.createAndBind');
      expect(foregroundLease, greaterThanOrEqualTo(0));
      expect(foregroundCreate, greaterThan(foregroundLease));
    },
  );

  test('badge synchronization is event-driven without one-second polling', () {
    final badge = File(
      'lib/app/badges/app_badge_coordinator.dart',
    ).readAsStringSync();
    final push = File(
      'lib/app/push/app_push_coordinator.dart',
    ).readAsStringSync();

    expect(badge, isNot(contains('Timer.periodic')));
    expect(badge, isNot(contains('Duration(seconds: 1)')));
    expect(badge, contains('refreshDurableCounts'));
    expect(push, contains('await _refreshDurableBadge()'));
  });

  test('Android call notification title does not duplicate app label', () {
    final renderer = File(
      'plugins/peerlink_message_notifications/android/src/main/java/'
      'org/simplegear/peerlink_message_notifications/'
      'PeerlinkCallNotificationRenderer.java',
    ).readAsStringSync();

    expect(renderer, contains('"Аудиовызов"'));
    expect(renderer, isNot(contains('"Аудиовызов PeerLink X"')));
  });
}
