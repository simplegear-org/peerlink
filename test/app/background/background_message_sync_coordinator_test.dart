import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  test('explicit wake triggers use the deadline-aware poll', () async {
    var ordinary = 0;
    var wakes = 0;
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async => ++ordinary,
      pollRelayForWake: ({relayServers, required deadline}) async {
        expect(deadline.isAfter(DateTime.now()), isTrue);
        return ++wakes;
      },
    );
    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.appResume,
    );
    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.coldStart,
    );
    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
    );
    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.foregroundPush,
    );
    expect(ordinary, 3);
    expect(wakes, 1);
  });

  test(
    'coalesces three overlapping push wake-ups into one extra pass',
    () async {
      final firstPollStarted = Completer<void>();
      final releaseFirstPoll = Completer<void>();
      var activePolls = 0;
      var maxActivePolls = 0;
      var pollCalls = 0;
      final coordinator = BackgroundMessageSyncCoordinator(
        pollRelay: ({relayServers}) async {
          pollCalls += 1;
          activePolls += 1;
          maxActivePolls = maxActivePolls < activePolls
              ? activePolls
              : maxActivePolls;
          try {
            if (pollCalls == 1) {
              firstPollStarted.complete();
              await releaseFirstPoll.future;
            }
            return 1;
          } finally {
            activePolls -= 1;
          }
        },
      );

      final first = coordinator.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
      );
      await firstPollStarted.future;
      final second = coordinator.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
      );
      final third = coordinator.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
      );
      releaseFirstPoll.complete();

      await Future.wait(<Future<void>>[first, second, third]);

      expect(maxActivePolls, 1);
      expect(pollCalls, 2);
    },
  );

  test('coalesces wake-ups into one bounded extra pass', () async {
    final firstPollStarted = Completer<void>();
    final releaseFirstPoll = Completer<void>();
    final calls = <List<String>?>[];
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async {
        calls.add(relayServers);
        if (calls.length == 1) {
          firstPollStarted.complete();
          await releaseFirstPoll.future;
        }
        return 1;
      },
    );

    final initial = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.coldStart,
    );
    await firstPollStarted.future;
    final coalesced = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      relayServers: const <String>[' https://relay.example '],
    );
    releaseFirstPoll.complete();
    await Future.wait(<Future<void>>[initial, coalesced]);

    expect(calls, <List<String>?>[
      null,
      <String>['https://relay.example'],
    ]);
  });

  test('wake during the next pass is served with its own admission', () async {
    final gates = [Completer<int>(), Completer<int>()];
    final entered = [Completer<void>(), Completer<void>()];
    var polls = 0;
    final hints = <List<String>?>[];
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) {
        hints.add(relayServers);
        final index = polls++;
        if (index < 2) {
          entered[index].complete();
          return gates[index].future;
        }
        return Future.value(1);
      },
    );
    final first = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.coldStart,
    );
    await entered[0].future;
    final second = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
    );
    gates[0].complete(1);
    await entered[1].future;
    final third = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.appResume,
      relayServers: ['https://late.example'],
    );
    gates[1].complete(1);
    await Future.wait([first, second, third]);
    await Future<void>.delayed(Duration.zero);
    expect(polls, 3);
    expect(hints.last, ['https://late.example']);
  });

  test('successful exact hint performs only one primary poll', () async {
    final calls = <List<String>?>[];
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async {
        calls.add(relayServers);
        return 1;
      },
    );
    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      relayServers: ['https://relay.example'],
      retryForRelayVisibility: true,
    );
    expect(calls, <List<String>?>[
      ['https://relay.example'],
    ]);
  });

  test('empty or incomplete hinted batch uses full fallback', () async {
    final calls = <List<String>?>[];
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async {
        calls.add(relayServers);
        return relayServers == null ? 1 : 0;
      },
    );
    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      relayServers: ['https://relay.example'],
    );
    expect(calls, <List<String>?>[
      ['https://relay.example'],
      null,
    ]);
  });

  test('keeps polling after a hinted relay failure', () async {
    final calls = <List<String>?>[];
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async {
        calls.add(relayServers);
        if (relayServers != null) {
          throw StateError('hint unavailable');
        }
        return 1;
      },
    );

    await coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      relayServers: const <String>['https://relay.example'],
    );

    expect(calls, <List<String>?>[
      <String>['https://relay.example'],
      null,
    ]);
  });

  test(
    'retries an empty push catch-up once for relay object visibility',
    () async {
      var polls = 0;
      final delays = <Duration>[];
      final coordinator = BackgroundMessageSyncCoordinator(
        pollRelay: ({relayServers}) async => ++polls == 1 ? 0 : 1,
        visibilityRetryDelay: const Duration(milliseconds: 1),
        delay: (duration) async {
          delays.add(duration);
        },
      );

      await coordinator.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
        retryForRelayVisibility: true,
      );

      expect(polls, 2);
      expect(delays, <Duration>[const Duration(milliseconds: 1)]);
    },
  );

  test('rejects a wake whose deadline passed before admission', () async {
    var polls = 0;
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async => ++polls,
    );
    await expectLater(
      coordinator.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
        deadline: DateTime.utc(2000),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(polls, 0);
  });

  test('timeout retains the active pass until late completion', () async {
    final release = Completer<int>();
    final entered = Completer<void>();
    final contexts = <InboundExecution>[];
    final coordinator = BackgroundMessageSyncCoordinator(
      pollRelay: ({relayServers}) async {
        final execution = InboundExecution.current!;
        contexts.add(execution);
        if (contexts.length == 1) {
          entered.complete();
          await release.future;
          execution.check(network: true);
        }
        return 1;
      },
      executionBudget: const Duration(seconds: 1),
    );
    final first = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      deadline: DateTime.now().add(const Duration(milliseconds: 40)),
    );
    final expired = expectLater(first, throwsA(isA<TimeoutException>()));
    await entered.future;
    final second = coordinator.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      deadline: DateTime.now().add(const Duration(milliseconds: 500)),
    );
    await expired;
    expect(contexts, hasLength(1));
    expect(contexts.single.canContinue, isFalse);
    release.complete(1);
    await second;
    expect(contexts, hasLength(2));
    expect(contexts.last.deadline.isAfter(contexts.first.deadline), isTrue);
    await coordinator.dispose();
  });

  test(
    'native cancellation fences ACK drain and disposal waits for cleanup',
    () async {
      final ackStarted = Completer<void>();
      final finishAtomicWrite = Completer<void>();
      final native = InboundCancellation();
      var newEffects = 0;
      final coordinator = BackgroundMessageSyncCoordinator(
        pollRelay: ({relayServers}) async => 1,
      );
      final wake = coordinator.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
        cancellation: native,
        afterWakePoll: (_) async {
          ackStarted.complete();
          await finishAtomicWrite.future;
          InboundExecution.current!.check();
          newEffects++;
        },
      );
      final cancelled = expectLater(
        wake,
        throwsA(
          isA<InboundStopped>().having(
            (error) => error.diagnosticReason,
            'reason',
            DiagnosticReason.backgroundNativeExpiration,
          ),
        ),
      );
      await ackStarted.future;
      native.cancel(DiagnosticReason.backgroundNativeExpiration);
      await cancelled;
      var disposed = false;
      final cleanup = coordinator.dispose().then((_) => disposed = true);
      expect(disposed, isFalse);
      finishAtomicWrite.complete();
      await cleanup;
      expect(newEffects, 0);
    },
  );
}
