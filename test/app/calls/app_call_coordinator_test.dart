import 'dart:async';

import 'package:peerlink/app/calls/app_call_coordinator.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/calls/platform/ios_callkit_service.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';
import 'package:test/test.dart';

void main() {
  test('native ownership change reconciles the ringing route only', () async {
    final calls = _FakeCallsApi();
    final callkit = _FakeIosCallkitService();
    final routes = <CallState>[];
    final coordinator = AppCallCoordinator(
      calls: calls,
      canHandleExternalInteraction: () => true,
      recordCall: (_) async {},
      syncCallRoute: (state) async => routes.add(state),
      refreshMissedCallsBadge: ({required markSeen}) async {},
      showCallsTab: () => fail('Presentation reconciliation must not open history'),
      onHistoryChanged: () {},
      showError: (_) {},
      iosCallkitService: callkit,
      androidCallNotifications: _FakeAndroidCallNotifications(),
    );
    coordinator.start();
    const ringing = CallState(
      phase: CallPhase.incomingRinging,
      direction: CallDirection.incoming,
      callId: 'presentation',
      peerId: 'peer',
    );
    calls.emit(ringing);
    await Future<void>.delayed(Duration.zero);
    routes.clear();
    callkit.changePresentation();
    await Future<void>.delayed(Duration.zero);
    expect(routes, [ringing]);
    calls.emit(ringing.copyWith(phase: CallPhase.connecting));
    await Future<void>.delayed(Duration.zero);
    routes.clear();
    callkit.changePresentation();
    await Future<void>.delayed(Duration.zero);
    expect(routes, isEmpty);
    await coordinator.dispose();
    await calls.dispose();
    await callkit.dispose();
  });

  test(
    'signaling invite presents native alert once and connecting dismisses it',
    () async {
      final calls = _FakeCallsApi();
      final callkit = _FakeIosCallkitService();
      final alerts = _FakeAndroidCallNotifications();
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: (_) async {},
        syncCallRoute: (_) async {},
        refreshMissedCallsBadge: ({required markSeen}) async {},
        showCallsTab: () {},
        onHistoryChanged: () {},
        showError: (_) {},
        iosCallkitService: callkit,
        androidCallNotifications: alerts,
        incomingCallerName: (_) => 'Contact',
      );
      coordinator.start();
      const ringing = CallState(
        phase: CallPhase.incomingRinging,
        peerId: 'peer',
        callId: 'signal-call',
        direction: CallDirection.incoming,
      );
      calls.emit(ringing);
      calls.emit(ringing.copyWith(speakerOn: true));
      await Future<void>.delayed(Duration.zero);
      expect(alerts.shown, ['peer/signal-call/Contact']);
      calls.emit(ringing.copyWith(phase: CallPhase.connecting));
      await Future<void>.delayed(Duration.zero);
      expect(alerts.connected, ['signal-call']);
      expect(alerts.cancelled, isEmpty);
      calls.emit(ringing.copyWith(phase: CallPhase.ended));
      await Future<void>.delayed(Duration.zero);
      expect(alerts.cancelled, ['signal-call']);
      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
    },
  );

  test(
    'background decline action affects only matching ringing call without opening tab',
    () async {
      final calls = _FakeCallsApi();
      final callkit = _FakeIosCallkitService();
      final actions = StreamController<(String, String)>.broadcast();
      final errors = <String>[];
      final alerts = _FakeAndroidCallNotifications();
      var tabOpens = 0;
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: (_) async {},
        syncCallRoute: (_) async {},
        refreshMissedCallsBadge: ({required markSeen}) async {},
        showCallsTab: () {
          tabOpens++;
        },
        onHistoryChanged: () {},
        showError: errors.add,
        iosCallkitService: callkit,
        androidCallNotifications: alerts,
        androidNotificationDeclines: actions.stream,
      );
      coordinator.start();
      calls.emit(
        const CallState(
          phase: CallPhase.incomingRinging,
          peerId: 'peer',
          callId: 'call',
          direction: CallDirection.incoming,
        ),
      );
      actions.add(('other', 'call'));
      actions.add(('peer', 'other'));
      await Future<void>.delayed(Duration.zero);
      expect(calls.declined, isEmpty);
      actions.add(('peer', 'call'));
      actions.add(('peer', 'call'));
      await Future<void>.delayed(Duration.zero);
      expect(calls.declined, ['peer/call']);
      expect(alerts.acknowledged, ['call']);
      expect(alerts.released, isEmpty);
      expect(tabOpens, 0);
      expect(errors, isEmpty);
      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
      await actions.close();
    },
  );

  test(
    'failed foreground decline releases native lease for Job fallback',
    () async {
      final calls = _FakeCallsApi()..rejectError = StateError('network');
      final callkit = _FakeIosCallkitService();
      final actions = StreamController<(String, String)>.broadcast();
      final alerts = _FakeAndroidCallNotifications();
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: (_) async {},
        syncCallRoute: (_) async {},
        refreshMissedCallsBadge: ({required markSeen}) async {},
        showCallsTab: () {},
        onHistoryChanged: () {},
        showError: (_) {},
        iosCallkitService: callkit,
        androidCallNotifications: alerts,
        androidNotificationDeclines: actions.stream,
      );
      coordinator.start();
      calls.emit(
        const CallState(
          phase: CallPhase.incomingRinging,
          peerId: 'peer',
          callId: 'call-fallback',
          direction: CallDirection.incoming,
        ),
      );

      actions.add(('peer', 'call-fallback'));
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(alerts.acknowledged, isEmpty);
      expect(alerts.released, ['call-fallback']);

      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
      await actions.close();
    },
  );

  for (final failed in [false, true]) {
    test(
      'decline handles a push-only invite with a live runtime (failure=$failed)',
      () async {
        final calls = _FakeCallsApi();
        final callkit = _FakeIosCallkitService();
        final actions = StreamController<(String, String)>.broadcast();
        final alerts = _FakeAndroidCallNotifications();
        final delivery = Completer<bool>();
        final records = <String>[];
        final context = DiagnosticLogger(
          console: (_) {},
          file: records.add,
          enabled: (_) => true,
        ).context();
        final storedDeclines = <(String, String)>[];
        var historyChanges = 0;
        final coordinator = AppCallCoordinator(
          calls: calls,
          canHandleExternalInteraction: () => false,
          recordCall: (_) async {},
          syncCallRoute: (_) async {},
          refreshMissedCallsBadge: ({required markSeen}) async {},
          showCallsTab: () => fail('Notification decline must not navigate'),
          onHistoryChanged: () => historyChanges++,
          showError: (_) {},
          iosCallkitService: callkit,
          androidCallNotifications: alerts,
          androidNotificationDeclines: actions.stream,
          declineStoredIncomingCall: ({required peerId, required callId}) {
            storedDeclines.add((peerId, callId));
            return delivery.future;
          },
        );
        context.run(coordinator.start);
        actions.add(('private-peer', 'private-call'));
        actions.add(('private-peer', 'private-call'));
        await Future<void>.delayed(Duration.zero);
        expect(storedDeclines, [('private-peer', 'private-call')]);
        expect(calls.declined, isEmpty);
        expect(alerts.acknowledged, isEmpty);
        if (failed) {
          delivery.completeError(
            StateError('Call decline relay delivery unavailable'),
          );
        } else {
          delivery.complete(true);
        }
        await Future<void>.delayed(Duration.zero);
        expect(alerts.acknowledged, failed ? isEmpty : ['private-call']);
        expect(alerts.released, failed ? ['private-call'] : isEmpty);
        expect(historyChanges, failed ? 0 : 1);
        final log = records.join('\n');
        expect(log, contains('CALL_NOTIFICATION_DECLINE'));
        expect(log, contains(failed ? 'relay_unavailable' : '"stage":"ack"'));
        expect(log, isNot(contains('private-call')));
        expect(log, isNot(contains('private-peer')));
        await coordinator.dispose();
        await calls.dispose();
        await callkit.dispose();
        await actions.close();
      },
    );
  }

  test(
    'answering dismisses native alert and marks background invite handled',
    () async {
      final calls = _FakeCallsApi();
      final callkit = _FakeIosCallkitService();
      final alerts = _FakeAndroidCallNotifications();
      final handled = <String>[];
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: (_) async {},
        syncCallRoute: (_) async {},
        refreshMissedCallsBadge: ({required markSeen}) async {},
        showCallsTab: () {},
        onHistoryChanged: () {},
        showError: (_) {},
        iosCallkitService: callkit,
        androidCallNotifications: alerts,
        onIncomingCallHandled: ({required peerId, required callId}) async =>
            handled.add('$peerId/$callId'),
      );
      coordinator.start();
      calls.emit(
        const CallState(
          phase: CallPhase.connecting,
          peerId: 'peer',
          callId: 'answering',
          direction: CallDirection.incoming,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(alerts.connected, ['answering']);
      expect(alerts.cancelled, isEmpty);
      expect(handled, ['peer/answering']);
      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
    },
  );

  test(
    'resume reconciles background cancellation without ending a newer call',
    () async {
      final calls = _FakeCallsApi();
      final callkit = _FakeIosCallkitService();
      final lookup = Completer<bool>();
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: (_) async {},
        syncCallRoute: (_) async {},
        refreshMissedCallsBadge: ({required markSeen}) async {},
        showCallsTab: () {},
        onHistoryChanged: () {},
        showError: (_) {},
        iosCallkitService: callkit,
        isIncomingCallEnded: ({required peerId, required callId}) =>
            lookup.future,
      );
      coordinator.start();
      calls.emit(
        const CallState(
          phase: CallPhase.incomingRinging,
          peerId: 'peer',
          callId: 'old',
          direction: CallDirection.incoming,
        ),
      );
      coordinator.reconcileIncomingCall();
      calls.emit(
        const CallState(
          phase: CallPhase.incomingRinging,
          peerId: 'peer',
          callId: 'new',
          direction: CallDirection.incoming,
        ),
      );
      lookup.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(calls.remoteEnds, isEmpty);
      coordinator.reconcileIncomingCall();
      await Future<void>.delayed(Duration.zero);
      expect(calls.remoteEnds, ['peer/new']);
      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
    },
  );

  test(
    'stats updates perform native dismiss and durable handled write once per call',
    () async {
      final calls = _FakeCallsApi();
      final callkit = _FakeIosCallkitService();
      final alerts = _FakeAndroidCallNotifications();
      var handledWrites = 0;
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: (_) async {},
        syncCallRoute: (_) async {},
        refreshMissedCallsBadge: ({required markSeen}) async {},
        showCallsTab: () {},
        onHistoryChanged: () {},
        showError: (_) {},
        iosCallkitService: callkit,
        androidCallNotifications: alerts,
        onIncomingCallHandled: ({required peerId, required callId}) async {
          handledWrites++;
        },
      );
      coordinator.start();
      calls.emit(
        const CallState(
          phase: CallPhase.connecting,
          peerId: 'peer',
          callId: 'stats-call',
          direction: CallDirection.incoming,
        ),
      );
      for (var i = 1; i <= 20; i++) {
        calls.emit(
          CallState(
            phase: CallPhase.active,
            peerId: 'peer',
            callId: 'stats-call',
            direction: CallDirection.incoming,
            bytesSent: i * 1024,
            bytesReceived: i * 2048,
          ),
        );
      }
      await Future<void>.delayed(Duration.zero);
      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
      expect(alerts.connected, ['stats-call']);
      expect(alerts.cancelled, isEmpty);
      expect(handledWrites, 1);
    },
  );

  test('records terminal call once and refreshes missed badge', () async {
    final calls = _FakeCallsApi();
    final callkit = _FakeIosCallkitService();
    var records = 0;
    var historyChanges = 0;
    var badgeRefreshes = 0;
    final coordinator = AppCallCoordinator(
      calls: calls,
      canHandleExternalInteraction: () => true,
      recordCall: (_) async {
        records++;
      },
      syncCallRoute: (_) async {},
      refreshMissedCallsBadge: ({required markSeen}) async {
        badgeRefreshes++;
        expect(markSeen, isFalse);
      },
      showCallsTab: () {},
      onHistoryChanged: () {
        historyChanges++;
      },
      showError: (_) {},
      iosCallkitService: callkit,
    );

    coordinator.start();
    calls.emit(
      const CallState(
        phase: CallPhase.ended,
        peerId: 'peer-a',
        callId: 'call-1',
        direction: CallDirection.outgoing,
      ),
    );
    calls.emit(
      const CallState(
        phase: CallPhase.ended,
        peerId: 'peer-a',
        callId: 'call-1',
        direction: CallDirection.outgoing,
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(records, 1);
    expect(historyChanges, 1);
    expect(badgeRefreshes, 1);
    await coordinator.dispose();
    await calls.dispose();
    await callkit.dispose();
  });

  test(
    'terminal snapshot at runtime attachment is persisted and remains unseen',
    () async {
      final calls = _FakeCallsApi()
        ..state = const CallState(
          phase: CallPhase.ended,
          peerId: 'peer',
          callId: 'missed',
          direction: CallDirection.incoming,
          debugStatus: 'Пропущен',
        );
      final callkit = _FakeIosCallkitService();
      var records = 0;
      final seen = <bool>[];
      final coordinator = _coordinator(
        calls,
        callkit,
        record: (_) async {
          records++;
        },
        refresh: ({required markSeen}) async {
          seen.add(markSeen);
        },
      );
      coordinator.start();
      calls.emit(calls.state);
      await Future<void>.delayed(Duration.zero);
      expect(records, 1);
      expect(seen, [false]);
      await coordinator.dispose();
      await calls.dispose();
      await callkit.dispose();
    },
  );

  test('CallKit opening a call route preserves unseen history', () async {
    final calls = _FakeCallsApi();
    final callkit = _FakeIosCallkitService();
    final seen = <bool>[];
    final coordinator = _coordinator(
      calls,
      callkit,
      record: (_) async {},
      refresh: ({required markSeen}) async {
        seen.add(markSeen);
      },
    );
    coordinator.start();
    callkit.open();
    await Future<void>.delayed(Duration.zero);
    expect(seen, [false]);
    await coordinator.dispose();
    await calls.dispose();
    await callkit.dispose();
  });

  test('persistence failure permits a later terminal replay', () async {
    final calls = _FakeCallsApi();
    final callkit = _FakeIosCallkitService();
    var attempts = 0;
    var refreshes = 0;
    final coordinator = _coordinator(
      calls,
      callkit,
      record: (_) async {
        if (++attempts == 1) throw StateError('storage');
      },
      refresh: ({required markSeen}) async {
        refreshes++;
      },
    );
    coordinator.start();
    const terminal = CallState(
      phase: CallPhase.ended,
      peerId: 'peer',
      callId: 'call',
      direction: CallDirection.incoming,
      debugStatus: 'Пропущен',
    );
    calls.emit(terminal);
    await Future<void>.delayed(Duration.zero);
    expect(refreshes, 0);
    calls.emit(terminal);
    await Future<void>.delayed(Duration.zero);
    expect(attempts, 2);
    expect(refreshes, 1);
    await coordinator.dispose();
    await calls.dispose();
    await callkit.dispose();
  });
}

AppCallCoordinator _coordinator(
  _FakeCallsApi calls,
  _FakeIosCallkitService callkit, {
  required AppCallRecorder record,
  required AppCallMissedBadgeRefresh refresh,
}) => AppCallCoordinator(
  calls: calls,
  canHandleExternalInteraction: () => true,
  recordCall: record,
  syncCallRoute: (_) async {},
  refreshMissedCallsBadge: refresh,
  showCallsTab: () {},
  onHistoryChanged: () {},
  showError: (_) {},
  iosCallkitService: callkit,
);

class _FakeCallsApi implements CallsApi {
  final _states = StreamController<CallState>.broadcast();

  CallState state = CallState.idle;
  final remoteEnds = <String>[];
  final declined = <String>[];
  Object? rejectError;
  @override
  Future<void> rejectIncomingCall() async {
    final error = rejectError;
    if (error != null) throw error;
    declined.add('${state.peerId}/${state.callId}');
    emit(state.copyWith(phase: CallPhase.ended, debugStatus: 'Отклонен'));
  }

  @override
  Future<void> endCallFromRemotePush({
    required String peerId,
    required String callId,
  }) async {
    remoteEnds.add('$peerId/$callId');
  }

  @override
  CallState get callState => state;

  @override
  Stream<CallState> get callStateStream => _states.stream;

  void emit(CallState state) {
    this.state = state;
    _states.add(state);
  }

  Future<void> dispose() => _states.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeIosCallkitService implements IosCallkitService {
  final _openCallScreen = StreamController<void>.broadcast();
  final _presentationChanges = StreamController<void>.broadcast();

  void open() => _openCallScreen.add(null);
  void changePresentation() => _presentationChanges.add(null);

  @override
  Stream<void> get onOpenCallScreen => _openCallScreen.stream;

  @override
  Stream<void> get onIncomingPresentationChanged => _presentationChanges.stream;

  @override
  Future<void> dispose() async {
    await _openCallScreen.close();
    await _presentationChanges.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAndroidCallNotifications extends AndroidCallNotificationService {
  final shown = <String>[];
  final acknowledged = <String>[];
  final released = <String>[];
  final cancelled = <String>[];
  final connected = <String>[];

  @override
  Future<void> showIncomingCall({
    required String peerId,
    required String callId,
    required bool isVideo,
    required String callerName,
  }) async => shown.add('$peerId/$callId/$callerName');

  @override
  Future<void> acknowledgeDecline(String callId) async {
    acknowledged.add(callId);
  }

  @override
  Future<void> releaseDecline(String callId) async {
    released.add(callId);
  }

  @override
  Future<void> cancelIncomingCall(String callId) async => cancelled.add(callId);

  @override
  Future<void> connectIncomingCall(String callId) async =>
      connected.add(callId);
}
