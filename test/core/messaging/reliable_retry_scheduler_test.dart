import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/messaging/reliable_pending_operation_store.dart';
import 'package:peerlink/core/messaging/reliable_retry_scheduler.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';

class _DelayedStateBox extends Fake implements ApplicationStateBox {
  final valuesByKey = <String, dynamic>{};
  Future<void>? delayNextUpdate;

  @override
  Future<void> update(String key, dynamic Function(dynamic) mutate) async {
    valuesByKey[key] = mutate(valuesByKey[key]);
    final delay = delayNextUpdate;
    delayNextUpdate = null;
    await delay;
  }
}

ReliablePendingOperation _operation(String id) =>
    ReliablePendingOperation.directOrGroupPayload(
      operationId: 'direct:peer-a:$id',
      targetId: 'peer-a',
      payload: <String, dynamic>{'id': id},
      operationKind: ReliablePendingOperationKind.directPayload,
      recipients: null,
      messageId: id,
      forcePlain: false,
    );

void main() {
  test(
    'a completed outbox removal preserves a concurrently queued replacement',
    () async {
      final state = _DelayedStateBox();
      final store = ReliablePendingOperationStore(
        stateBox: state,
        stateKey: 'pending',
        log: (_) {},
      );
      final original = _operation('same');
      await store.upsert(original);
      final diskCommit = Completer<void>();
      state.delayNextUpdate = diskCommit.future;
      final removal = store.remove(original.operationId);
      final replacement = _operation('same');
      await store.upsert(replacement);
      diskCommit.complete();
      await removal;
      expect(store.snapshot().single, same(replacement));
      expect(state.valuesByKey['pending'], [replacement.toJson()]);
    },
  );
  test(
    'expired key transport is discarded and an active signed attempt keeps its deadline',
    () async {
      final t = DateTime.now().millisecondsSinceEpoch;
      ReliablePendingOperation ack(
        String id,
        int sentAt, {
        RelayEnvelope? signed,
      }) => ReliablePendingOperation.directOrGroupPayload(
        operationId: id,
        targetId: 'peer',
        payload: {'kind': 'groupKeyAck', 'sentAtMs': sentAt},
        operationKind: ReliablePendingOperationKind.directPayload,
        recipients: null,
        messageId: id,
        forcePlain: false,
      )..signedKeyEnvelope = signed;
      final expired = ack(
        'expired',
        t - const Duration(days: 31).inMilliseconds,
      );
      final envelope = RelayEnvelope(
        id: 'wire-id',
        from: 'self',
        to: 'peer',
        timestampMs: t - const Duration(days: 29).inMilliseconds,
        ttlSeconds: 2592000,
        payload: Uint8List.fromList([1]),
        signature: Uint8List.fromList([2]),
        senderSigningPublicKey: Uint8List.fromList([3]),
      );
      final active = ack('active', t, signed: envelope)..attempts = 8;
      final restored = ReliablePendingOperation.fromJson(active.toJson())!;
      final pending = [expired, restored];
      final delivered = <String>[];
      final scheduler = ReliableRetryScheduler(
        isDisposed: () => false,
        isRelayEnabled: () => true,
        hasPendingOperations: () => pending.isNotEmpty,
        pendingOperations: () => List.of(pending),
        removeOperation: (id) async =>
            pending.removeWhere((op) => op.operationId == id),
        persistOperations: () async {},
        retryOperation: (op) async {
          delivered.add(op.operationId);
          return false;
        },
        onError: (_, _) => fail('unexpected retry exception'),
        onGiveUp: (op) => expect(op.operationId, 'expired'),
        log: (_) {},
      );
      await scheduler.retryDueOperations();
      expect(delivered, ['active']);
      expect(pending, [restored]);
      expect(restored.attempts, 9);
      expect(restored.keyDeadlineMs, active.keyDeadlineMs);
      expect(restored.signedKeyEnvelope?.toJson(), envelope.toJson());
    },
  );
  test(
    'restored group write denied by membership is terminal and correlated',
    () async {
      final operation = ReliablePendingOperation.directOrGroupPayload(
        operationId: 'private-operation',
        targetId: 'group:private',
        payload: {'text': 'private-content'},
        operationKind: ReliablePendingOperationKind.groupPayload,
        recipients: ['private-recipient'],
        messageId: 'private-message',
        forcePlain: false,
      );
      final pending = [operation];
      final lines = <String>[];
      final logger = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
      );
      final scheduler = ReliableRetryScheduler(
        isDisposed: () => false,
        isRelayEnabled: () => true,
        hasPendingOperations: () => pending.isNotEmpty,
        pendingOperations: () => [...pending],
        removeOperation: (id) async =>
            pending.removeWhere((op) => op.operationId == id),
        persistOperations: () async => fail('Terminal denial was rescheduled'),
        retryOperation: (_) async =>
            throw RelayGroupMembershipRejected.sender(RelayWriteReceipt.empty),
        onError: (_, _) => fail('Terminal denial was rescheduled'),
        onGiveUp: (_) {},
        log: (_) {},
      );
      await logger.context().run(scheduler.retryDueOperations);
      expect(pending, isEmpty);
      final records = lines
          .map((s) => jsonDecode(s) as Map)
          .where((e) => e['event_code'] == 'RELIABLE_RETRY');
      expect(records.map((e) => e['result']), ['start', 'failed']);
      expect(records.last['reason_code'], 'group_sender_not_member');
      expect(records.map((e) => e['operation_id']).toSet(), hasLength(1));
      expect(lines.join(), isNot(contains('private-')));
    },
  );
  test(
    'retry timer scope cannot mix independent pending operation traces',
    () async {
      final logger = DiagnosticLogger(
        console: (_) {},
        file: (_) {},
        enabled: (_) => true,
      );
      final schedulingContext = logger.context();
      final ids = <String>[];
      final operations = [_operation('PRIVATE_ONE'), _operation('PRIVATE_TWO')];
      final scheduler = ReliableRetryScheduler(
        isDisposed: () => false,
        isRelayEnabled: () => true,
        hasPendingOperations: () => operations.isNotEmpty,
        pendingOperations: () => List.of(operations),
        removeOperation: (_) async {},
        persistOperations: () async {},
        retryOperation: (_) async {
          ids.add(DiagnosticContext.current!.operationId);
          expect(DiagnosticContext.current!.logger, same(logger));
          return false;
        },
        onError: (_, _) {},
        onGiveUp: (_) {},
        log: (_) {},
      );
      await schedulingContext.run(scheduler.retryDueOperations);
      expect(ids.toSet(), hasLength(2));
      expect(ids, isNot(contains(schedulingContext.operationId)));
    },
  );
  test('retryDueOperations skips concurrent runs', () async {
    final logs = <String>[];
    final operation = _operation('message-1');
    final retryCompleter = Completer<bool>();
    var retryCalls = 0;

    final scheduler = ReliableRetryScheduler(
      isDisposed: () => false,
      isRelayEnabled: () => true,
      hasPendingOperations: () => true,
      pendingOperations: () => <ReliablePendingOperation>[operation],
      removeOperation: (_) async {},
      persistOperations: () async {},
      retryOperation: (_) {
        retryCalls += 1;
        return retryCompleter.future;
      },
      onError: (_, _) {},
      onGiveUp: (_) {},
      log: logs.add,
    );

    final firstRun = scheduler.retryDueOperations();
    await scheduler.retryDueOperations();
    retryCompleter.complete(false);
    await firstRun;

    expect(retryCalls, 1);
    expect(logs, contains('pending:retry skipped reason=in-progress'));
  });

  test('OS wake waits for retry cleanup before submitting an ACK', () async {
    final old = _operation('old');
    final ack = ReliablePendingOperation.directOrGroupPayload(
      operationId: 'ack',
      targetId: 'peer',
      payload: {
        'kind': 'groupKeyAck',
        'sentAtMs': DateTime.now().millisecondsSinceEpoch,
      },
      operationKind: ReliablePendingOperationKind.directPayload,
      recipients: null,
      messageId: 'ack',
      forcePlain: false,
    );
    final pending = [old];
    final cleanup = Completer<bool>();
    final calls = <String>[];
    final scheduler = ReliableRetryScheduler(
      isDisposed: () => false,
      isRelayEnabled: () => true,
      hasPendingOperations: () => pending.isNotEmpty,
      pendingOperations: () => List.of(pending),
      removeOperation: (id) async =>
          pending.removeWhere((op) => op.operationId == id),
      persistOperations: () async {},
      retryOperation: (op) async {
        calls.add(op.operationId);
        return op == old ? await cleanup.future : true;
      },
      onError: (_, _) {},
      onGiveUp: (_) {},
      log: (_) {},
    );
    final first = scheduler.retryDueOperations();
    pending.add(ack);
    final execution = InboundExecution(
      deadline: DateTime.now().add(const Duration(seconds: 5)),
      cancellation: InboundCancellation(),
      isNse: false,
    );
    final wake = execution.run(
      () => scheduler.retryDueOperations(keyControlsOnly: true),
    );
    expect(calls, [old.operationId]);
    cleanup.complete(true);
    await first;
    await wake;
    expect(calls, [old.operationId, ack.operationId]);
    expect(pending, isEmpty);
  });

  test('retryDueOperations caps due operations per tick', () async {
    final logs = <String>[];
    final operations = List<ReliablePendingOperation>.generate(
      5,
      (index) => _operation('message-$index'),
    );
    var retryCalls = 0;
    var persistCalls = 0;

    final scheduler = ReliableRetryScheduler(
      isDisposed: () => false,
      isRelayEnabled: () => true,
      hasPendingOperations: () => true,
      pendingOperations: () => operations,
      removeOperation: (_) async {},
      persistOperations: () async {
        persistCalls += 1;
      },
      retryOperation: (_) async {
        retryCalls += 1;
        return false;
      },
      onError: (_, _) {},
      onGiveUp: (_) {},
      log: logs.add,
      maxOperationsPerTick: 2,
    );

    await scheduler.retryDueOperations();

    expect(retryCalls, 2);
    expect(persistCalls, 2);
    expect(
      logs,
      contains(
        'pending:retry tick total=5 due=5 max=2 capped=true '
        'relayEnabled=true',
      ),
    );
  });

  test('retryDueOperations gives up after max attempts', () async {
    final logs = <String>[];
    final operation = _operation('message-1');
    final removed = <String>[];
    final givenUp = <ReliablePendingOperation>[];
    var retryCalls = 0;

    final scheduler = ReliableRetryScheduler(
      isDisposed: () => false,
      isRelayEnabled: () => true,
      hasPendingOperations: () => true,
      pendingOperations: () => <ReliablePendingOperation>[operation],
      removeOperation: (operationId) async {
        removed.add(operationId);
      },
      persistOperations: () async {},
      retryOperation: (_) async {
        retryCalls += 1;
        return false;
      },
      onError: (_, _) {},
      onGiveUp: givenUp.add,
      log: logs.add,
      maxAttempts: 3,
    );

    await scheduler.retryDueOperations();
    operation.nextAttemptMs = 0;
    await scheduler.retryDueOperations();
    operation.nextAttemptMs = 0;
    await scheduler.retryDueOperations();

    expect(retryCalls, 3);
    expect(removed, <String>[operation.operationId]);
    expect(givenUp, <ReliablePendingOperation>[operation]);
    expect(logs.any((item) => item.startsWith('pending:retry giveup')), isTrue);
  });

  test(
    'retryDueOperations removes restored operation that exceeded attempts',
    () async {
      final logs = <String>[];
      final operation = _operation('message-1')..attempts = 4;
      final removed = <String>[];
      final givenUp = <ReliablePendingOperation>[];
      var retryCalls = 0;

      final scheduler = ReliableRetryScheduler(
        isDisposed: () => false,
        isRelayEnabled: () => true,
        hasPendingOperations: () => true,
        pendingOperations: () => <ReliablePendingOperation>[operation],
        removeOperation: (operationId) async {
          removed.add(operationId);
        },
        persistOperations: () async {},
        retryOperation: (_) async {
          retryCalls += 1;
          return false;
        },
        onError: (_, _) {},
        onGiveUp: givenUp.add,
        log: logs.add,
        maxAttempts: 3,
      );

      await scheduler.retryDueOperations();

      expect(retryCalls, 0);
      expect(removed, <String>[operation.operationId]);
      expect(givenUp, <ReliablePendingOperation>[operation]);
      expect(
        logs.any((item) => item.contains('reason=max-attempts-before-send')),
        isTrue,
      );
    },
  );
}
