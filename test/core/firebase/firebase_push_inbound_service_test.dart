import 'dart:io';
import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:peerlink/core/firebase/firebase_push_callback_registry.dart';
import 'package:peerlink/core/notification/notification_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/core/firebase/firebase_push_inbound_service.dart';
import 'package:peerlink/core/firebase/firebase_push_presentation_handler.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/peer_access_control_service.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late StorageService storage;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tempDir = await Directory.systemTemp.createTemp(
      'peerlink_firebase_inbound_',
    );
    storage = StorageService();
    await storage.initForTesting(rootDirectory: tempDir);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    FirebasePushCallbackRegistry.onPushOpened = null;
    FirebasePushCallbackRegistry.onBackgroundPush = null;
    await StorageService.resetForTesting();
    await tempDir.delete(recursive: true);
  });

  test(
    'iOS duplicate and failed wake still await existing durable owner',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      FirebasePushInboundService(
        storage: storage,
        selfCheckConsumer: (_) async => false,
      );
      var attempts = 0;
      final durable = Completer<void>();
      FirebasePushCallbackRegistry.onBackgroundPush = (_) async {
        attempts++;
        if (attempts == 1) throw TimeoutException('deadline');
        await durable.future;
      };
      final payload = <String, dynamic>{
        'type': 'direct_update',
        'purpose': 'message_wakeup',
        'fromPeerId': 'peer-retry',
        'relayMessageId': 'durable-retry',
        'directPeerId': 'peer-retry',
      };
      await expectLater(
        FirebasePushPresentationHandler.handleIosBackgroundMessage(payload),
        throwsA(isA<TimeoutException>()),
      );
      var completed = false;
      final duplicate =
          FirebasePushPresentationHandler.handleIosBackgroundMessage(
            payload,
          ).then((_) {
            completed = true;
          });
      await Future<void>.delayed(Duration.zero);
      expect(attempts, 2);
      expect(completed, isFalse);
      durable.complete();
      await duplicate;
      expect(completed, isTrue);
    },
  );

  test(
    'background call invite/end renders without message notification or badge hint',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      await inbound.handleBackgroundMessage(
        const RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': 'call',
            'mediaType': 'video',
          },
        ),
        presentNotification: false,
        applyBadgeHint: false,
      );
      expect(port.shown, 1);
      expect(port.video, isTrue);
      await inbound.handleBackgroundMessage(
        const RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': 'call',
            'callAction': 'end',
          },
        ),
        presentNotification: false,
        applyBadgeHint: false,
      );
      expect(port.cancelled, ['call']);
    },
  );

  test(
    'call privacy observes committed changes and rejects expired invites',
    () async {
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      const invite = RemoteMessage(
        data: {'type': 'call_invite', 'callerUserId': 'peer', 'callId': 'call'},
      );
      await inbound.handleBackgroundMessage(
        invite,
        presentNotification: false,
        applyBadgeHint: false,
      );
      expect(port.shown, 0); // contacts-only default
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      await inbound.handleBackgroundMessage(
        invite,
        presentNotification: false,
        applyBadgeHint: false,
      );
      expect(port.shown, 1);
      await storage.getSettings().put(
        PeerAccessControlService.blockedPeersKey,
        ['peer'],
      );
      await inbound.handleBackgroundMessage(
        invite,
        presentNotification: false,
        applyBadgeHint: false,
      );
      expect(port.shown, 1);
      await storage.getSettings().put(
        PeerAccessControlService.blockedPeersKey,
        <String>[],
      );
      await inbound.handleBackgroundMessage(
        RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': DateTime.now()
                .subtract(const Duration(minutes: 3))
                .microsecondsSinceEpoch
                .toString(),
          },
        ),
        presentNotification: false,
        applyBadgeHint: false,
      );
      expect(port.shown, 1);
    },
  );

  test(
    'background cancellation commits one missed call, badge and restart suppression',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      const invite = RemoteMessage(
        data: {
          'type': 'call_invite',
          'callerUserId': 'peer',
          'callId': 'background-call',
        },
      );
      const end = RemoteMessage(
        data: {
          'type': 'call_invite',
          'callerUserId': 'peer',
          'callId': 'background-call',
          'callAction': 'end',
        },
      );
      await inbound.handleBackgroundMessage(invite);
      await inbound.handleBackgroundMessage(end);
      await inbound.handleBackgroundMessage(end);
      final repository = CallLogRepository(storage: storage);
      expect(await repository.loadMissedCallsBadgeCount(), 1);
      expect(await NotificationService.instance.readStoredBadgeCount(), 1);
      expect(await repository.readAll(), hasLength(1));
      final restartedStorage = StorageService();
      await restartedStorage.initForTesting(rootDirectory: tempDir);
      expect(
        await CallLogRepository(
          storage: restartedStorage,
        ).isIncomingPushEnded(peerId: 'peer', callId: 'background-call'),
        isTrue,
      );
      await FirebasePushInboundService(
        storage: restartedStorage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      ).handleBackgroundMessage(invite);
      expect(port.shown, 1);
      await repository.markMissedCallsSeen();
      await inbound.handleBackgroundMessage(end);
      expect(await repository.loadMissedCallsBadgeCount(), 0);
    },
  );

  test(
    'expired cold invite records missed once without a ringing notification',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      final callId = DateTime.now()
          .subtract(const Duration(seconds: 45))
          .microsecondsSinceEpoch
          .toString();
      final message = RemoteMessage(
        data: {'type': 'call_invite', 'callerUserId': 'peer', 'callId': callId},
      );
      await inbound.handleBackgroundMessage(message);
      await inbound.handleBackgroundMessage(message);
      final repository = CallLogRepository(storage: storage);
      expect(port.shown, 0);
      expect(await repository.loadMissedCallsBadgeCount(), 1);
      expect(await repository.readAll(), hasLength(1));
      expect(await NotificationService.instance.readStoredBadgeCount(), 1);
      expect(
        await repository.isIncomingPushEnded(peerId: 'peer', callId: callId),
        isTrue,
      );
      await repository.markMissedCallsSeen();
      await inbound.handleBackgroundMessage(message);
      expect(await NotificationService.instance.readStoredBadgeCount(), 0);
    },
  );

  test('expired accepted invite cannot become a missed call', () async {
    await storage.getSettings().put(
      PeerAccessControlService.allowMessagesOnlyFromContactsKey,
      false,
    );
    final callId = DateTime.now()
        .subtract(const Duration(seconds: 45))
        .microsecondsSinceEpoch
        .toString();
    final repository = CallLogRepository(storage: storage);
    await repository.markIncomingPushHandled(peerId: 'peer', callId: callId);
    await repository.finishIncomingPush(peerId: 'peer', callId: callId);
    await repository.recordExpiredIncomingCall(peerId: 'peer', callId: callId);
    expect(await repository.loadMissedCallsBadgeCount(), 0);
  });

  test(
    'end before invite stays silent and counts missed once invite is known',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      await inbound.handleBackgroundMessage(
        const RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': 'early-end',
            'mediaType': 'end',
          },
        ),
      );
      expect(
        await CallLogRepository(storage: storage).loadMissedCallsBadgeCount(),
        0,
      );
      await inbound.handleBackgroundMessage(
        const RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': 'early-end',
          },
        ),
      );
      expect(port.shown, 0);
      expect(
        await CallLogRepository(storage: storage).loadMissedCallsBadgeCount(),
        1,
      );
      expect(await NotificationService.instance.readStoredBadgeCount(), 1);
    },
  );

  test(
    'answered call and delayed invite do not produce alert or missed badge',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      final repository = CallLogRepository(storage: storage);
      await repository.markIncomingPushHandled(
        peerId: 'peer',
        callId: 'answered',
      );
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      await inbound.handleBackgroundMessage(
        const RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': 'answered',
          },
        ),
      );
      await inbound.handleBackgroundMessage(
        const RemoteMessage(
          data: {
            'type': 'call_invite',
            'callerUserId': 'peer',
            'callId': 'answered',
            'callAction': 'end',
          },
        ),
      );
      expect(port.shown, 0);
      expect(await repository.loadMissedCallsBadgeCount(), 0);
    },
  );

  test(
    'foreground invite and end are distinct despite sharing type and callId',
    () async {
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      final received = <String>[];
      FirebasePushCallbackRegistry.onPushOpened =
          (data, {required source}) async {
            received.add(data['callAction'] as String? ?? 'invite');
          };
      final port = _CallNotifications();
      final inbound = FirebasePushInboundService(
        storage: storage,
        callNotifications: port,
        selfCheckConsumer: (_) async => false,
      );
      const invite = RemoteMessage(
        data: {
          'type': 'call_invite',
          'callerUserId': 'peer',
          'callId': 'foreground-distinct',
        },
      );
      const end = RemoteMessage(
        data: {
          'type': 'call_invite',
          'callerUserId': 'peer',
          'callId': 'foreground-distinct',
          'callAction': 'end',
        },
      );
      await inbound.handleForegroundMessage(invite);
      await inbound.handleForegroundMessage(end);
      await inbound.handleForegroundMessage(end);
      expect(received, ['invite', 'end']);
      expect(port.cancelled, ['foreground-distinct', 'foreground-distinct']);
    },
  );

  test(
    'consumes a self-check received while the app is in foreground',
    () async {
      var calls = 0;
      final inbound = FirebasePushInboundService(
        storage: storage,
        selfCheckConsumer: (data) async {
          calls += 1;
          expect(data['type'], 'push_self_check_v1');
          return true;
        },
      );

      await inbound.handleForegroundMessage(
        const RemoteMessage(
          data: <String, dynamic>{'type': 'push_self_check_v1'},
        ),
      );

      expect(calls, 1);
    },
  );

  test(
    'consumes a self-check restored through the presentation pipeline',
    () async {
      var calls = 0;
      final inbound = FirebasePushInboundService(
        storage: storage,
        selfCheckConsumer: (data) async {
          calls += 1;
          expect(data['type'], 'push_self_check_v1');
          return true;
        },
      );

      await inbound.handleOpenedMessage(
        const RemoteMessage(
          data: <String, dynamic>{'type': 'push_self_check_v1'},
        ),
      );

      expect(calls, 1);
    },
  );
}

class _CallNotifications extends AndroidCallNotificationService {
  int shown = 0;
  bool? video;
  final cancelled = <String>[];
  @override
  Future<void> showIncomingCall({
    required String peerId,
    required String callId,
    required bool isVideo,
    required String callerName,
  }) async {
    shown++;
    video = isVideo;
  }

  @override
  Future<void> cancelIncomingCall(String callId) async {
    cancelled.add(callId);
  }
}
