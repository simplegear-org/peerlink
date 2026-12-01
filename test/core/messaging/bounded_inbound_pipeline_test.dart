// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/bounded_inbound_pipeline.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  final start = DateTime.utc(2026);
  late DateTime now;
  late InboundCancellation cancellation;
  late List<RelayEnvelope> envelopes;
  late List<String> delivered;
  late List<InboundNotification> notifications;
  late BoundedInboundPipeline pipeline;
  late int fetches;
  Future<RelayFetchResult> Function(InboundExecution)? fetch;
  Future<InboundDeliveryOutcome> Function(
    RelayFetchedEnvelope,
    InboundExecution,
  )?
  deliver;

  RelayEnvelope envelope(int n, {int bytes = 10}) => RelayEnvelope(
    id: '$n',
    from: 'sender',
    to: 'receiver',
    timestampMs: n,
    ttlSeconds: 100,
    payload: Uint8List(bytes),
    signature: Uint8List(64),
    senderSigningPublicKey: Uint8List(32),
  );
  InboundExecution execution({
    InboundLimits limits = const InboundLimits(),
    Duration? duration,
  }) => InboundExecution(
    deadline: start.add(duration ?? const Duration(seconds: 20)),
    now: () => now,
    cancellation: cancellation,
    limits: limits,
  );

  setUp(() {
    now = start;
    cancellation = InboundCancellation();
    envelopes = [envelope(1), envelope(2)];
    delivered = [];
    notifications = [];
    fetches = 0;
    fetch = null;
    deliver = null;
    pipeline = BoundedInboundPipeline(
      fetch: (context) async {
        fetches++;
        return fetch != null
            ? fetch!(context)
            : RelayFetchResult(
                messages: envelopes,
                cursor: null,
                hadSuccessfulServer: true,
              );
      },
      deliver: (item, context) async {
        if (deliver != null) return deliver!(item, context);
        delivered.add(item.envelope.id);
        return const InboundDeliveryOutcome(
          durable: true,
          notification: InboundNotification(),
        );
      },
      notify: (value) async => notifications.add(value),
    );
  });

  test('normal bounded batch and safe notification fallback', () async {
    final result = await pipeline.run(execution());
    expect(result.status, InboundRunStatus.completed);
    expect(result.handled, 2);
    expect(notifications.map((n) => n.displayLabel), ['PeerLink', 'PeerLink']);
  });
  test('empty batch', () async {
    envelopes.clear();
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.completed,
    );
    expect(notifications, isEmpty);
  });
  test('count admission leaves next envelope untouched', () async {
    final result = await pipeline.run(
      execution(limits: const InboundLimits(maxMessages: 1)),
    );
    expect(result.status, InboundRunStatus.partial);
    expect(delivered, ['1']);
  });
  test('byte admission leaves oversized envelope untouched', () async {
    final result = await pipeline.run(
      execution(limits: const InboundLimits(maxBytes: 15)),
    );
    expect(result.status, InboundRunStatus.partial);
    expect(delivered, ['1']);
  });
  test(
    'deadline before network, including minimum operation reserve',
    () async {
      expect(
        (await pipeline.run(
          execution(duration: const Duration(milliseconds: 550)),
        )).status,
        InboundRunStatus.deadlineReached,
      );
      expect(fetches, 0);
    },
  );
  test('fake clock deadline during fetch forbids delivery', () async {
    fetch = (_) async {
      now = start.add(const Duration(seconds: 20));
      return RelayFetchResult(
        messages: envelopes,
        cursor: null,
        hadSuccessfulServer: true,
      );
    };
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.deadlineReached,
    );
    expect(delivered, isEmpty);
  });
  test(
    'real timer bounds a stalled fetch; late completion is harmless',
    () async {
      final pending = Completer<RelayFetchResult>();
      fetch = (_) => pending.future;
      final result = await pipeline.run(
        execution(
          duration: const Duration(milliseconds: 520),
          limits: const InboundLimits(
            minimumOperationTime: Duration(milliseconds: 1),
          ),
        ),
      );
      expect(result.status, InboundRunStatus.deadlineReached);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.retryRequired,
      );
      pending.complete(
        RelayFetchResult(
          messages: envelopes,
          cursor: null,
          hadSuccessfulServer: true,
        ),
      );
      await pipeline.waitForIdle();
      expect(delivered, isEmpty);
    },
  );
  test('cancel before fetch', () async {
    cancellation.cancel();
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.cancelled,
    );
    expect(fetches, 0);
  });
  test(
    'cancel stalled processing returns without waiting for native completion',
    () async {
      final entered = Completer<void>();
      final pending = Completer<InboundDeliveryOutcome>();
      deliver = (_, _) {
        entered.complete();
        return pending.future;
      };
      final running = pipeline.run(execution());
      await entered.future;
      cancellation.cancel();
      expect((await running).status, InboundRunStatus.cancelled);
      expect(pipeline.isBusy, true);
      pending.complete(const InboundDeliveryOutcome(durable: true));
      await pipeline.waitForIdle();
      expect(notifications, isEmpty);
    },
  );
  test('two consumers cannot overlap, even between operations', () async {
    final entered = Completer<void>();
    final pending = Completer<RelayFetchResult>();
    fetch = (_) {
      entered.complete();
      return pending.future;
    };
    final first = pipeline.run(execution());
    await entered.future;
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.retryRequired,
    );
    pending.complete(
      RelayFetchResult(
        messages: envelopes,
        cursor: null,
        hadSuccessfulServer: true,
      ),
    );
    expect((await first).status, InboundRunStatus.completed);
    expect(fetches, 1);
  });
  test('incomplete durable handling forbids projection', () async {
    deliver = (_, _) async => const InboundDeliveryOutcome(durable: false);
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.retryRequired,
    );
    expect(notifications, isEmpty);
  });
  for (final reason in [
    DiagnosticReason.decryptDeferred,
    DiagnosticReason.mediaDeferred,
    DiagnosticReason.inboundDispatchIgnored,
    DiagnosticReason.inboundGroupKeyRequestDeferred,
    DiagnosticReason.inboundGroupKeyAckDeferred,
    DiagnosticReason.inboundGroupMembershipDenied,
  ]) {
    test(
      '$reason leaves the failed envelope replayable and handles the next one',
      () async {
        deliver = (item, _) async {
          delivered.add(item.envelope.id);
          if (item.envelope.id == envelopes.first.id) {
            throw InboundStopped(
              InboundRunStatus.retryRequired,
              reason: reason,
            );
          }
          return const InboundDeliveryOutcome(
            durable: true,
            notification: InboundNotification(),
          );
        };
        final context = execution();
        final result = await pipeline.run(context);
        expect(result.status, InboundRunStatus.retryRequired);
        expect(context.check, returnsNormally);
        expect(result.handled, 1);
        expect(delivered.length, 2);
        expect(notifications.length, 1);
      },
    );
  }
  test(
    'attempt cap counts failed envelopes, not only successful commits',
    () async {
      var attempts = 0;
      deliver = (_, _) async {
        attempts++;
        throw const InboundStopped(
          InboundRunStatus.retryRequired,
          reason: DiagnosticReason.decryptDeferred,
        );
      };
      final result = await pipeline.run(
        execution(limits: const InboundLimits(maxMessages: 1)),
      );
      expect(attempts, 1);
      expect(result.status, InboundRunStatus.partial);
      expect(result.handled, 0);
      expect(notifications, isEmpty);
    },
  );
  test('storage failure stops before unrelated delivery', () async {
    var attempts = 0;
    deliver = (_, _) async {
      attempts++;
      throw const InboundStopped(InboundRunStatus.storageUnavailable);
    };
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.storageUnavailable,
    );
    expect(attempts, 1);
    expect(notifications, isEmpty);
  });
  test(
    'unsupported known control still stops before unrelated delivery',
    () async {
      var attempts = 0;
      deliver = (_, _) async {
        attempts++;
        throw const InboundStopped(
          InboundRunStatus.retryRequired,
          reason: DiagnosticReason.inboundDispatchUnsupported,
        );
      };
      final context = execution();
      expect(
        (await pipeline.run(context)).status,
        InboundRunStatus.retryRequired,
      );
      expect(attempts, 1);
      expect(notifications, isEmpty);
      expect(context.check, throwsA(isA<InboundStopped>()));
    },
  );
  for (final status in [
    InboundRunStatus.storageUnavailable,
    InboundRunStatus.networkUnavailable,
    InboundRunStatus.retryRequired,
    InboundRunStatus.fatalConfigurationError,
  ]) {
    test('fixed sanitized failure category $status', () async {
      fetch = (_) async => throw InboundStopped(status);
      expect((await pipeline.run(execution())).status, status);
      expect(notifications, isEmpty);
    });
  }
  test('network unavailable response', () async {
    fetch = (_) async => RelayFetchResult(
      cursor: null,
      messages: [],
      hadSuccessfulServer: false,
      allServersUnavailable: true,
    );
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.networkUnavailable,
    );
  });
  test('invalid configuration does not call ports', () async {
    expect(
      (await pipeline.run(
        execution(limits: const InboundLimits(maxMessages: 0)),
      )).status,
      InboundRunStatus.fatalConfigurationError,
    );
    expect(fetches, 0);
  });
  test('media bytes must be known and fit the separate budget', () {
    final context = execution();
    expect(() => context.admitBlob(1), throwsA(isA<InboundStopped>()));
    final allowed = execution(limits: const InboundLimits(maxBlobBytes: 12));
    allowed.admitBlob(8);
    expect(() => allowed.admitBlob(5), throwsA(isA<InboundStopped>()));
    expect(() => allowed.admitBlob(0), throwsA(isA<InboundStopped>()));
  });
  test(
    'completed blob settles actual bytes without releasing concurrent reservations',
    () {
      final allowed = execution(limits: const InboundLimits(maxBlobBytes: 12));
      final first = allowed.reserveBlob(8);
      final second = allowed.reserveBlob(4);
      expect(() => allowed.reserveBlob(1), throwsA(isA<InboundStopped>()));
      first.complete(3);
      expect(allowed.blobBytes, 7);
      expect(() => first.complete(1), throwsStateError);
      expect(() => second.complete(5), throwsStateError);
      expect(allowed.blobBytes, 7);
      second.complete(4);
      expect(allowed.blobBytes, 7);
      allowed.reserveBlob(
        5,
      ); // unfinished/failed reservation retains its full cap
      expect(allowed.blobBytes, 12);
    },
  );
}
