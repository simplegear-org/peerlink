import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/calls/call_control_reliable_payload.dart';
import 'package:peerlink/core/calls/call_log_entry.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/calls/application/call_notification_decline_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late StorageService storage;
  late CallLogRepository repository;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('call-notification-decline-');
    storage = StorageService(rootDirectoryResolver: () async => root);
    await storage.init();
    repository = CallLogRepository(storage: storage);
  });
  tearDown(() async {
    await StorageService.resetForTesting();
    await root.delete(recursive: true);
  });
  Future<void> invite() => repository
      .rememberIncomingPush(
        peerId: 'peer',
        callId: 'call',
        contactName: 'Caller',
      )
      .then((_) {});
  test(
    'decline commits once, sends standard reject, suppresses replay and missed badge',
    () async {
      await invite();
      var sends = 0;
      final service = CallNotificationDeclineService(
        repository: repository,
        sendControl: ({required peerId, required callId, required text}) async {
          sends++;
          final signal = const CallControlReliablePayload().decode(
            fromPeerId: 'self',
            toPeerId: peerId,
            text: text,
          )!;
          expect(peerId, 'peer');
          expect(callId, 'call');
          expect(signal.type, 'call_reject');
          expect(signal.data['callId'], 'call');
        },
      );
      await service.decline(peerId: 'peer', callId: 'call');
      await service.decline(peerId: 'peer', callId: 'call');
      await repository.finishIncomingPush(peerId: 'peer', callId: 'call');
      expect(sends, 1);
      expect(
        (await repository.readAll()).single.status,
        CallLogStatus.declined,
      );
      expect(await repository.loadMissedCallsBadgeCount(), 0);
      expect(
        await repository.isIncomingPushEnded(peerId: 'peer', callId: 'call'),
        true,
      );
      expect(
        await repository.rememberIncomingPush(
          peerId: 'peer',
          callId: 'call',
          contactName: 'Caller',
        ),
        false,
      );
      expect(await repository.loadPendingNotificationDeclines(), isEmpty);
    },
  );
  test(
    'failed delivery retries after storage reopen with one declined history entry',
    () async {
      await invite();
      await expectLater(
        CallNotificationDeclineService(
          repository: repository,
          sendControl:
              ({required peerId, required callId, required text}) async =>
                  throw StateError('offline'),
        ).decline(peerId: 'peer', callId: 'call'),
        throwsStateError,
      );
      final reopened = StorageService(rootDirectoryResolver: () async => root);
      await reopened.initLightweight();
      final reopenedRepository = CallLogRepository(storage: reopened);
      expect(await reopenedRepository.loadPendingNotificationDeclines(), [
        (peerId: 'peer', callId: 'call'),
      ]);

      // Short-lived push lifecycle may disappear; durable recovery must not.
      await reopened.getCalls().update(
        'incoming_push_lifecycle',
        (_) => <String, dynamic>{},
      );

      var sends = 0;
      final recovery = await CallNotificationDeclineService(
        repository: reopenedRepository,
        sendControl: ({required peerId, required callId, required text}) async {
          sends++;
        },
      ).recoverPending();
      expect(sends, 1);
      expect(recovery.attempted, 1);
      expect(recovery.completed, 1);
      expect(recovery.failed, 0);
      expect(
        await reopenedRepository.loadPendingNotificationDeclines(),
        isEmpty,
      );
      expect(
        (await reopenedRepository.readAll()).single.status,
        CallLogStatus.declined,
      );
    },
  );
  test('failed durable recovery stays pending for a later runtime', () async {
    await invite();
    await expectLater(
      CallNotificationDeclineService(
        repository: repository,
        sendControl:
            ({required peerId, required callId, required text}) async =>
                throw StateError('offline'),
      ).decline(peerId: 'peer', callId: 'call'),
      throwsStateError,
    );

    final recovery = await CallNotificationDeclineService(
      repository: repository,
      sendControl: ({required peerId, required callId, required text}) async =>
          throw StateError('still offline'),
    ).recoverPending();

    expect(recovery.attempted, 1);
    expect(recovery.completed, 0);
    expect(recovery.failed, 1);
    expect(await repository.loadPendingNotificationDeclines(), [
      (peerId: 'peer', callId: 'call'),
    ]);
  });

  test(
    'unknown, wrong peer, accepted and remote-ended notifications do not send reject',
    () async {
      var sends = 0;
      final service = CallNotificationDeclineService(
        repository: repository,
        sendControl: ({required peerId, required callId, required text}) async {
          sends++;
        },
      );
      await service.decline(peerId: 'peer', callId: 'unknown');
      await invite();
      await service.decline(peerId: 'other', callId: 'call');
      await repository.markIncomingPushHandled(peerId: 'peer', callId: 'call');
      await service.decline(peerId: 'peer', callId: 'call');
      await repository.rememberIncomingPush(
        peerId: 'peer',
        callId: 'ended',
        contactName: 'Caller',
      );
      await repository.finishIncomingPush(peerId: 'peer', callId: 'ended');
      await service.decline(peerId: 'peer', callId: 'ended');
      expect(sends, 0);
      expect((await repository.readAll()).single.status, CallLogStatus.missed);
    },
  );
}
