import 'dart:async';

import 'package:peerlink/app/push/app_push_coordinator.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/firebase/firebase_messaging_service.dart';
import 'package:peerlink/core/firebase/firebase_push_callback_registry.dart';
import 'package:peerlink/core/firebase/firebase_push_payload.dart';
import 'package:peerlink/core/firebase/firebase_push_presentation_handler.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/runtime/moderation_policy_service.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() {
    FirebaseMessagingService.onGroupMembersUpdateFromPush = null;
    FirebaseMessagingService.onModerationPolicyFromPush = null;
    FirebaseMessagingService.onPushOpened = null;
    FirebaseMessagingService.onBackgroundPush = null;
  });

  test('call invite opens calls tab and presents incoming call', () async {
    final facade = _FakeNodeFacade();
    var callsTabShown = false;
    var badgeRefreshed = false;
    bool? seen;
    var routeSynced = false;
    final coordinator = AppPushCoordinator(
      calls: facade,
      messageSync: BackgroundMessageSyncCoordinator(
        pollRelay: facade.pollRelay,
      ),
      onGroupMembersUpdate: (_, {sourcePeerId}) async {},
      onModerationPolicy: (_, {required source}) async {},
      shouldDropExternalInteraction: (_) => false,
      shouldDropOpenedPush: (_, {required source}) => false,
      refreshMissedCallsBadge: ({required markSeen}) async {
        badgeRefreshed = true;
        seen = markSeen;
      },
      refreshDurableBadge: () async {},
      syncCallRoute: (_) async {
        routeSynced = true;
      },
      canHandleExternalInteraction: () => true,
      showCallsTab: () {
        callsTabShown = true;
      },
      showChatsTab: () {},
      openChatFromPush: (_) async {},
    );

    coordinator.register();
    await FirebaseMessagingService.onPushOpened!.call({
      'type': 'call_invite',
      'fromPeerId': 'peer-a',
      'callId': 'call-1',
      'mediaType': 'video',
    }, source: 'opened');
    await Future<void>.delayed(Duration.zero);

    expect(facade.presentedIncomingPeerId, 'peer-a');
    expect(facade.presentedIncomingCallId, 'call-1');
    expect(facade.presentedIncomingMediaType, CallMediaType.video);
    expect(callsTabShown, isTrue);
    expect(badgeRefreshed, isTrue);
    expect(seen, isFalse);
    expect(routeSynced, isTrue);
  });

  test(
    'foreground message push polls relay without opening chats tab',
    () async {
      final facade = _FakeNodeFacade();
      var chatsTabShown = false;
      var durableBadgeRefreshes = 0;
      var wakePolls = 0;
      final coordinator = AppPushCoordinator(
        calls: facade,
        messageSync: BackgroundMessageSyncCoordinator(
          pollRelay: facade.pollRelay,
          pollRelayForWake: ({relayServers, required deadline}) async {
            wakePolls++;
            return 0;
          },
        ),
        onGroupMembersUpdate: (_, {sourcePeerId}) async {},
        onModerationPolicy: (_, {required source}) async {},
        shouldDropExternalInteraction: (_) => false,
        shouldDropOpenedPush: (_, {required source}) => false,
        refreshMissedCallsBadge: ({required markSeen}) async {},
        refreshDurableBadge: () async {
          durableBadgeRefreshes++;
        },
        syncCallRoute: (_) async {},
        canHandleExternalInteraction: () => true,
        showCallsTab: () {},
        showChatsTab: () {
          chatsTabShown = true;
        },
        openChatFromPush: (_) async {},
      );

      coordinator.register();
      await FirebaseMessagingService.onPushOpened!.call({
        'type': 'message',
        'fromPeerId': 'peer-a',
      }, source: 'foreground');

      expect(facade.polls, 1);
      expect(wakePolls, 0);
      expect(durableBadgeRefreshes, 1);
      expect(chatsTabShown, isFalse);
    },
  );

  test(
    'queued foreground delivery preserves source and never navigates',
    () async {
      final facade = _FakeNodeFacade();
      var routes = 0;
      await FirebasePushCallbackRegistry.emitPushOpened({
        'type': 'direct_update',
        'purpose': 'message_wakeup',
        'directPeerId': 'peer-a',
      }, source: 'foreground');
      final coordinator = AppPushCoordinator(
        calls: facade,
        messageSync: BackgroundMessageSyncCoordinator(
          pollRelay: facade.pollRelay,
        ),
        onGroupMembersUpdate: (_, {sourcePeerId}) async {},
        onModerationPolicy: (_, {required source}) async {},
        shouldDropExternalInteraction: (_) => false,
        shouldDropOpenedPush: (_, {required source}) => false,
        refreshMissedCallsBadge: ({required markSeen}) async {},
        refreshDurableBadge: () async {},
        syncCallRoute: (_) async {},
        canHandleExternalInteraction: () => true,
        showCallsTab: () => routes++,
        showChatsTab: () => routes++,
        openChatFromPush: (_) async {
          routes++;
        },
      );
      coordinator.register();
      await FirebasePushCallbackRegistry.consumePendingOpenedPushIfAny();
      for (final source in [
        'foreground',
        'native-fallback',
        'pending',
        'background',
      ]) {
        await FirebasePushCallbackRegistry.emitPushOpened({
          'type': 'direct_update',
          'purpose': 'message_wakeup',
          'directPeerId': 'peer-a',
        }, source: source);
      }
      expect(routes, 0);
      await FirebasePushCallbackRegistry.emitPushOpened({
        'type': 'direct_update',
        'purpose': 'message_wakeup',
        'directPeerId': 'peer-a',
      }, source: 'opened');
      expect(routes, 1);
      coordinator.dispose();
    },
  );

  test(
    'group push refreshes committed history after an empty relay poll',
    () async {
      final steps = <String>[];
      final coordinator = AppPushCoordinator(
        calls: _FakeNodeFacade(),
        messageSync: BackgroundMessageSyncCoordinator(
          delay: (_) async {},
          pollRelay: ({relayServers}) async {
            steps.add('poll');
            return 0;
          },
        ),
        onGroupMembersUpdate: (_, {sourcePeerId}) async {},
        onModerationPolicy: (_, {required source}) async {},
        shouldDropExternalInteraction: (_) => false,
        shouldDropOpenedPush: (_, {required source}) => false,
        refreshMissedCallsBadge: ({required markSeen}) async {},
        refreshDurableBadge: () async {
          steps.add('badge');
        },
        reconcileGroupMessages: (groupId) async {
          steps.add(groupId);
        },
        drainGroupKeyAcknowledgements: (deadline) async {
          expect(deadline.isAfter(DateTime.now()), isTrue);
          steps.add('ack-drain');
        },
        refreshGroupKeyProjection: (groupId) =>
            steps.add('projection:$groupId'),
        syncCallRoute: (_) async {},
        canHandleExternalInteraction: () => true,
        showCallsTab: () => fail('unexpected calls navigation'),
        showChatsTab: () => fail('unexpected chats navigation'),
        openChatFromPush: (_) async => fail('unexpected chat navigation'),
      );
      coordinator.register();
      addTearDown(coordinator.dispose);

      final message = {
        'type': 'group_update',
        'purpose': 'message_wakeup',
        'groupId': 'group:fixture',
      };
      await FirebaseMessagingService.onPushOpened!.call(
        message,
        source: 'foreground',
      );
      expect(steps, ['poll', 'group:fixture', 'badge']);

      steps.clear();
      await FirebaseMessagingService.onBackgroundPush!.call(message);
      expect(steps, ['poll', 'poll', 'ack-drain', 'group:fixture', 'badge']);

      steps.clear();
      await FirebaseMessagingService.onBackgroundPush!.call({
        'type': 'direct_update',
        'purpose': 'control_wakeup',
        'wakeUpOnly': true,
        'groupId': 'group:fixture',
        'keyVersion': 2,
      });
      expect(steps, ['poll', 'poll', 'ack-drain', 'projection:group:fixture']);
    },
  );

  test('message wake-up opens its local chat after relay catch-up', () async {
    final facade = _FakeNodeFacade();
    FirebasePushPayload? opened;
    final coordinator = AppPushCoordinator(
      calls: facade,
      messageSync: BackgroundMessageSyncCoordinator(
        pollRelay: facade.pollRelay,
      ),
      onGroupMembersUpdate: (_, {sourcePeerId}) async {},
      onModerationPolicy: (_, {required source}) async {},
      shouldDropExternalInteraction: (_) => false,
      shouldDropOpenedPush: (_, {required source}) => false,
      refreshMissedCallsBadge: ({required markSeen}) async {},
      refreshDurableBadge: () async {},
      syncCallRoute: (_) async {},
      canHandleExternalInteraction: () => true,
      showCallsTab: () {},
      showChatsTab: () {},
      openChatFromPush: (payload) async {
        opened = payload;
      },
    );

    coordinator.register();
    await FirebaseMessagingService.onPushOpened!.call(<String, dynamic>{
      'type': 'direct_update',
      'purpose': 'message_wakeup',
      'directPeerId': 'peer-a',
    }, source: 'opened');

    expect(facade.polls, 2);
    expect(opened?.directPeerId, 'peer-a');
  });

  test('control wake-up never opens a local chat or a tab', () async {
    final facade = _FakeNodeFacade();
    var chatsTabShown = false;
    var chatOpened = false;
    final coordinator = AppPushCoordinator(
      calls: facade,
      messageSync: BackgroundMessageSyncCoordinator(
        pollRelay: facade.pollRelay,
      ),
      onGroupMembersUpdate: (_, {sourcePeerId}) async {},
      onModerationPolicy: (_, {required source}) async {},
      shouldDropExternalInteraction: (_) => false,
      shouldDropOpenedPush: (_, {required source}) => false,
      refreshMissedCallsBadge: ({required markSeen}) async {},
      refreshDurableBadge: () async {},
      syncCallRoute: (_) async {},
      canHandleExternalInteraction: () => true,
      showCallsTab: () {},
      showChatsTab: () {
        chatsTabShown = true;
      },
      openChatFromPush: (_) async {
        chatOpened = true;
      },
    );

    coordinator.register();
    await FirebaseMessagingService.onPushOpened!.call(<String, dynamic>{
      'type': 'direct_update',
      'purpose': 'control_wakeup',
      'wakeUpOnly': true,
    }, source: 'opened');

    expect(facade.polls, 1);
    expect(chatsTabShown, isFalse);
    expect(chatOpened, isFalse);
  });

  test('dispose clears registered firebase callbacks', () {
    final coordinator = AppPushCoordinator(
      calls: _FakeNodeFacade(),
      messageSync: BackgroundMessageSyncCoordinator(
        pollRelay: _FakeNodeFacade().pollRelay,
      ),
      onGroupMembersUpdate: (_, {sourcePeerId}) async {},
      onModerationPolicy: (_, {required source}) async {},
      shouldDropExternalInteraction: (_) => false,
      shouldDropOpenedPush: (_, {required source}) => false,
      refreshMissedCallsBadge: ({required markSeen}) async {},
      refreshDurableBadge: () async {},
      syncCallRoute: (_) async {},
      canHandleExternalInteraction: () => true,
      showCallsTab: () {},
      showChatsTab: () {},
      openChatFromPush: (_) async {},
    );

    coordinator.register();
    expect(FirebaseMessagingService.onPushOpened, isNotNull);
    expect(FirebaseMessagingService.onGroupMembersUpdateFromPush, isNotNull);
    expect(FirebaseMessagingService.onModerationPolicyFromPush, isNotNull);
    expect(FirebaseMessagingService.onBackgroundPush, isNotNull);

    coordinator.dispose();

    expect(FirebaseMessagingService.onPushOpened, isNull);
    expect(FirebaseMessagingService.onGroupMembersUpdateFromPush, isNull);
    expect(FirebaseMessagingService.onModerationPolicyFromPush, isNull);
    expect(FirebaseMessagingService.onBackgroundPush, isNull);
  });

  test('iOS silent background push catches up without opening a tab', () async {
    final facade = _FakeNodeFacade();
    var chatsTabShown = false;
    var durableBadgeRefreshes = 0;
    final coordinator = AppPushCoordinator(
      calls: facade,
      messageSync: BackgroundMessageSyncCoordinator(
        pollRelay: facade.pollRelay,
      ),
      onGroupMembersUpdate: (_, {sourcePeerId}) async {},
      onModerationPolicy: (_, {required source}) async {},
      shouldDropExternalInteraction: (_) => false,
      shouldDropOpenedPush: (_, {required source}) => false,
      refreshMissedCallsBadge: ({required markSeen}) async {},
      refreshDurableBadge: () async {
        durableBadgeRefreshes++;
      },
      syncCallRoute: (_) async {},
      canHandleExternalInteraction: () => true,
      showCallsTab: () {},
      showChatsTab: () {
        chatsTabShown = true;
      },
      openChatFromPush: (_) async {},
    );

    coordinator.register();
    await FirebaseMessagingService.onBackgroundPush!.call(<String, dynamic>{
      'type': 'direct_update',
      'wakeUpOnly': true,
      'relay': <String, dynamic>{
        'servers': <String>['https://relay.example'],
      },
    });

    expect(facade.polls, 3);
    expect(durableBadgeRefreshes, 0);
    expect(chatsTabShown, isFalse);
  });

  test(
    'queued iOS background wake drains after registration and awaits catch-up',
    () async {
      final pollGate = Completer<void>();
      final badgeDone = Completer<void>();
      final facade = _FakeNodeFacade(pollGate: pollGate.future, pollResult: 1);

      final queuedWake = FirebasePushCallbackRegistry.emitBackgroundPush(
        <String, dynamic>{
          'type': 'direct_update',
          'purpose': 'message_wakeup',
          'directPeerId': 'peer-a',
          'relay': <String, dynamic>{
            'servers': <String>['https://relay.example'],
          },
        },
      );
      await Future<void>.delayed(Duration.zero);
      expect(facade.polls, 0);

      final coordinator = AppPushCoordinator(
        calls: facade,
        messageSync: BackgroundMessageSyncCoordinator(
          pollRelay: facade.pollRelay,
        ),
        onGroupMembersUpdate: (_, {sourcePeerId}) async {},
        onModerationPolicy: (_, {required source}) async {},
        shouldDropExternalInteraction: (_) => false,
        shouldDropOpenedPush: (_, {required source}) => false,
        refreshMissedCallsBadge: ({required markSeen}) async {},
        refreshDurableBadge: () async {
          if (!badgeDone.isCompleted) badgeDone.complete();
        },
        syncCallRoute: (_) async {},
        canHandleExternalInteraction: () => true,
        showCallsTab: () {},
        showChatsTab: () {},
        openChatFromPush: (_) async {},
      );

      coordinator.register();
      await Future<void>.delayed(Duration.zero);
      expect(facade.polls, 1);
      expect(badgeDone.isCompleted, isFalse);

      pollGate.complete();
      await queuedWake;
      await badgeDone.future;
      expect(facade.polls, 1);
    },
  );

  test(
    'FlutterFire fallback preserves a shorter native deadline and strips metadata',
    () async {
      final deadline = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch + 5000,
      );
      FirebasePushCallbackRegistry.onBackgroundPush = (data) async {
        expect(FirebasePushCallbackRegistry.backgroundDeadline, deadline);
        expect(data, {'type': 'direct_update'});
      };
      await FirebasePushPresentationHandler.handleIosBackgroundMessage(
        <String, dynamic>{
          'type': 'direct_update',
          'peerlink_runner_deadline_ms': deadline.millisecondsSinceEpoch,
          'peerlink_runner_wake_token': 'test-only',
        },
      );
    },
  );

  test(
    'registration cancels the queue timer while admitted work is still active',
    () async {
      Timer? admissionTimer;
      final gate = Completer<void>();
      final wake = runZoned(
        () => FirebasePushCallbackRegistry.emitBackgroundPush({
          'type': 'direct_update',
        }),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == const Duration(seconds: 15)) admissionTimer = timer;
            return timer;
          },
        ),
      );
      var completed = false;
      final completedWake = wake.then((_) => completed = true);
      expect(admissionTimer?.isActive, isTrue);
      FirebasePushCallbackRegistry.onBackgroundPush = (_) => gate.future;
      final draining =
          FirebasePushCallbackRegistry.consumePendingBackgroundPushIfAny();
      expect(admissionTimer?.isActive, isFalse);
      expect(completed, isFalse);
      gate.complete();
      await draining;
      expect(await completedWake, isTrue);
    },
  );

  test(
    'early wake burst drains concurrently through one bounded catch-up',
    () async {
      final gate = Completer<void>();
      final wakes = List.generate(
        16,
        (index) => FirebasePushCallbackRegistry.emitBackgroundPush({
          'type': 'direct_update',
        }),
      );
      var polls = 0;
      final sync = BackgroundMessageSyncCoordinator(
        pollRelay: ({relayServers}) async {
          polls++;
          await gate.future;
          return 1;
        },
      );
      FirebasePushCallbackRegistry.onBackgroundPush = (data) =>
          sync.requestSync(trigger: BackgroundMessageSyncTrigger.pushWakeup);
      final drain =
          FirebasePushCallbackRegistry.consumePendingBackgroundPushIfAny();
      await Future<void>.delayed(Duration.zero);
      expect(polls, 1);
      gate.complete();
      await Future.wait([...wakes, drain]);
      expect(polls, 1);
    },
  );

  test('moderation policy push is dispatched through coordinator', () async {
    final snapshot = ModerationPolicySnapshot.clear().copyWith(
      state: ModerationPolicyState.warning,
    );
    ModerationPolicySnapshot? receivedSnapshot;
    String? receivedSource;
    final coordinator = AppPushCoordinator(
      calls: _FakeNodeFacade(),
      messageSync: BackgroundMessageSyncCoordinator(
        pollRelay: _FakeNodeFacade().pollRelay,
      ),
      onGroupMembersUpdate: (_, {sourcePeerId}) async {},
      onModerationPolicy: (snapshot, {required source}) async {
        receivedSnapshot = snapshot;
        receivedSource = source;
      },
      shouldDropExternalInteraction: (_) => false,
      shouldDropOpenedPush: (_, {required source}) => false,
      refreshMissedCallsBadge: ({required markSeen}) async {},
      refreshDurableBadge: () async {},
      syncCallRoute: (_) async {},
      canHandleExternalInteraction: () => true,
      showCallsTab: () {},
      showChatsTab: () {},
      openChatFromPush: (_) async {},
    );

    coordinator.register();
    await FirebaseMessagingService.onModerationPolicyFromPush!.call(
      snapshot,
      source: 'foreground',
    );

    expect(receivedSnapshot, same(snapshot));
    expect(receivedSource, 'foreground');
  });
}

class _FakeNodeFacade implements CallsApi, NetworkApi {
  _FakeNodeFacade({this.pollGate, this.pollResult = 0});

  final Future<void>? pollGate;
  final int pollResult;
  String? presentedIncomingPeerId;
  String? presentedIncomingCallId;
  CallMediaType? presentedIncomingMediaType;
  int polls = 0;

  @override
  CallState get callState => const CallState(
    phase: CallPhase.incomingRinging,
    peerId: 'peer-a',
    callId: 'call-1',
    direction: CallDirection.incoming,
  );

  @override
  Future<void> presentIncomingCallFromPush({
    required String peerId,
    required String callId,
    CallMediaType mediaType = CallMediaType.audio,
  }) async {
    presentedIncomingPeerId = peerId;
    presentedIncomingCallId = callId;
    presentedIncomingMediaType = mediaType;
  }

  @override
  Future<void> endCallFromRemotePush({
    required String peerId,
    required String callId,
  }) async {}

  @override
  Future<int> pollRelay({List<String>? relayServers}) async {
    polls++;
    final gate = pollGate;
    if (gate != null) {
      await gate;
    }
    return pollResult;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
