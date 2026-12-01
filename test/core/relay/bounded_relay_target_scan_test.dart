import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

Map<String, dynamic> envelope(String id, int n) => RelayEnvelope(
  id: id,
  from: 'PRIVATE_SENDER',
  to: 'PRIVATE_RECIPIENT',
  timestampMs: n,
  ttlSeconds: 86400,
  payload: Uint8List.fromList([1, 2, 3]),
  signature: Uint8List(0),
  senderSigningPublicKey: Uint8List(0),
).toJson();

void main() {
  late List<String> logs;
  late InboundExecution execution;
  setUp(() {
    logs = [];
    execution = InboundExecution(
      deadline: DateTime.now().add(const Duration(seconds: 15)),
      cancellation: InboundCancellation(),
      diagnostic: DiagnosticLogger(
        console: (_) => throw StateError('PRIVATE_SINK'),
        file: logs.add,
        enabled: (_) => true,
      ).context(),
    );
  });
  for (final allDown in [false, true]) {
    test('bounded health classifies each replica allDown=$allDown', () async {
      final started = <String>[];
      final release = Completer<void>();
      final relay = HttpRelayClient(
        servers: ['https://one.test', 'https://two.test', 'https://three.test'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            started.add(request.url.host);
            if (started.length == 3) release.complete();
            await release.future;
            if (request.url.host == 'one.test') {
              throw TimeoutException('PRIVATE_NETWORK');
            }
            return http.Response(
              '{}',
              !allDown && request.url.host == 'three.test' ? 200 : 503,
            );
          }
          expect(request.url.host, 'three.test');
          return http.Response(
            jsonEncode({
              'messages': [envelope('PRIVATE_TARGET', 1)],
              'cursor': 'PRIVATE_TARGET',
            }),
            200,
          );
        }),
      );
      final result = await relay.fetchBounded(
        'PRIVATE_RECIPIENT',
        execution,
        priorityEnvelopeId: 'PRIVATE_TARGET',
      );
      expect(started.length, 3);
      expect(result.hadSuccessfulServer, !allDown);
      expect(result.allServersUnavailable, allDown);
      if (!allDown) expect(result.messages.single.id, 'PRIVATE_TARGET');
      final records = logs.map((line) => jsonDecode(line) as Map).toList();
      final health = records
          .where((r) => r['checkpoint'] == 'relay_health_probe')
          .toList();
      expect(health.where((r) => r['result'] == 'start'), hasLength(3));
      final completed = health.where((r) => r['result'] != 'start').toList();
      expect(completed, hasLength(3));
      expect(completed.map((r) => r['endpoint_slot']).toSet(), {
        'relay-1',
        'relay-2',
        'relay-3',
      });
      expect(
        completed.singleWhere(
          (r) => r['endpoint_slot'] == 'relay-1',
        )['reason_code'],
        'network_timeout',
      );
      expect(
        completed.singleWhere(
          (r) => r['endpoint_slot'] == 'relay-2',
        )['http_status'],
        503,
      );
      expect(
        completed.every(
          (r) =>
              r['operation_id'] == execution.diagnostic.operationId &&
              r['run_id'] == execution.diagnostic.runId,
        ),
        true,
      );
      for (final secret in ['PRIVATE', 'one.test', 'two.test', 'three.test']) {
        expect(logs.join(), isNot(contains(secret)));
      }
    });
  }
  test(
    'per-replica pages find target behind first page and keep original cursor',
    () async {
      final calls = <Uri>[];
      final relay = HttpRelayClient(
        servers: ['https://one.test', 'https://two.test'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') return http.Response('{}', 200);
          calls.add(request.url);
          final host = request.url.host;
          final cursor = request.url.queryParameters['cursor'];
          final rows = cursor == 'committed'
              ? [
                  for (var n = 0; n < 9; n++) envelope('PRIVATE_OLD_$n', n),
                  envelope('$host-end', 9),
                ]
              : [envelope('PRIVATE_TARGET', 11)];
          if (cursor != 'committed') expect(cursor, '$host-end');
          return http.Response(
            jsonEncode({'messages': rows, 'cursor': rows.last['id']}),
            200,
          );
        }),
      );
      final result = await relay.fetchBounded(
        'PRIVATE_RECIPIENT',
        execution,
        cursor: 'committed',
        priorityEnvelopeId: 'PRIVATE_TARGET',
      );
      expect(calls, hasLength(4));
      expect(result.fetchedMessages, hasLength(10));
      expect(result.fetchedMessages.first.envelope.id, 'PRIVATE_TARGET');
      expect(result.fetchedMessages.first.relayServers, [
        'https://one.test',
        'https://two.test',
      ]);
      expect(result.cursor, 'committed');
      expect(calls.every((u) => u.queryParameters['limit'] == '10'), true);
      expect(
        calls.every((u) => u.path == '/relay/fetch'),
        true,
      ); // No ACK/download.
      expect(logs.join(), isNot(contains('PRIVATE')));
      final events = logs
          .map(jsonDecode)
          .whereType<Map>()
          .where((r) => r['checkpoint'] == 'relay_notification_target_scan');
      expect(
        events.every(
          (r) => r['operation_id'] == execution.diagnostic.operationId,
        ),
        true,
      );
      expect(events.last['result'], 'success');
    },
  );
  test('three pages stop search without persisting scan cursor', () async {
    var fetches = 0;
    final relay = HttpRelayClient(
      servers: ['https://limit.test'],
      httpClient: MockClient((r) async {
        if (r.url.path == '/health') return http.Response('{}', 200);
        fetches++;
        final rows = [
          for (var n = (fetches - 1) * 10; n < fetches * 10; n++)
            envelope('old$n', n),
        ];
        return http.Response(
          jsonEncode({'messages': rows, 'cursor': rows.last['id']}),
          200,
        );
      }),
    );
    final result = await relay.fetchBounded(
      'PRIVATE_RECIPIENT',
      execution,
      cursor: 'committed',
      priorityEnvelopeId: 'PRIVATE_ABSENT',
    );
    expect(fetches, 3);
    expect(result.fetchedMessages, hasLength(10));
    expect(result.cursor, 'committed');
    expect(jsonDecode(logs.last)['reason_code'], 'relay_target_scan_limit');
    expect(logs.join(), isNot(contains('PRIVATE')));
  });
  test('repeated server cursor cannot loop', () async {
    var fetches = 0;
    final relay = HttpRelayClient(
      servers: ['https://stuck.test'],
      httpClient: MockClient((r) async {
        if (r.url.path == '/health') return http.Response('{}', 200);
        fetches++;
        return http.Response(
          jsonEncode({
            'messages': [for (var n = 0; n < 10; n++) envelope('old$n', n)],
            'cursor': 'fixed',
          }),
          200,
        );
      }),
    );
    await relay.fetchBounded(
      'PRIVATE_RECIPIENT',
      execution,
      priorityEnvelopeId: 'PRIVATE_ABSENT',
    );
    expect(fetches, 2);
    expect(
      jsonDecode(logs.last)['reason_code'],
      'relay_target_scan_no_progress',
    );
  });
  for (final cancel in [false, true]) {
    test(
      'later page respects ${cancel ? 'cancellation' : 'shared byte budget'}',
      () async {
        final firstBody = jsonEncode({
          'messages': [
            for (var n = 0; n < 10; n++) envelope('PRIVATE_1_$n', n),
          ],
          'cursor': 'page1',
        });
        execution = InboundExecution(
          deadline: DateTime.now().add(const Duration(seconds: 15)),
          cancellation: InboundCancellation(),
          limits: InboundLimits(
            maxBytes: cancel ? 512 * 1024 : utf8.encode(firstBody).length + 100,
          ),
        );
        var fetches = 0;
        final relay = HttpRelayClient(
          servers: ['https://budget.test'],
          httpClient: MockClient((r) async {
            if (r.url.path == '/health') return http.Response('{}', 200);
            fetches++;
            if (cancel && fetches == 2) execution.cancellation.cancel();
            final rows = [
              for (var n = 0; n < 10; n++) envelope('PRIVATE_${fetches}_$n', n),
            ];
            return http.Response(
              jsonEncode({'messages': rows, 'cursor': 'page$fetches'}),
              200,
            );
          }),
        );
        await expectLater(
          relay.fetchBounded(
            'PRIVATE_RECIPIENT',
            execution,
            priorityEnvelopeId: 'PRIVATE_ABSENT',
          ),
          throwsA(isA<InboundStopped>()),
        );
        expect(fetches, lessThanOrEqualTo(2));
        expect(
          execution.receivedBytes,
          lessThanOrEqualTo(execution.limits.maxBytes),
        );
      },
    );
  }
  test('invalid target refuses before network', () async {
    var calls = 0;
    final relay = HttpRelayClient(
      servers: ['https://invalid.test'],
      httpClient: MockClient((r) async {
        calls++;
        return http.Response('{}', 200);
      }),
    );
    await expectLater(
      relay.fetchBounded(
        'PRIVATE_RECIPIENT',
        execution,
        priorityEnvelopeId: 'bad\nvalue',
      ),
      throwsA(isA<InboundStopped>()),
    );
    expect(calls, 0);
  });
  test('later pages never renew the original deadline', () async {
    var now = DateTime.utc(2026, 11, 5);
    execution = InboundExecution(
      deadline: now.add(const Duration(seconds: 3)),
      now: () => now,
      cancellation: InboundCancellation(),
    );
    var fetches = 0;
    final relay = HttpRelayClient(
      servers: ['https://deadline.test'],
      httpClient: MockClient((r) async {
        if (r.url.path == '/health') return http.Response('{}', 200);
        fetches++;
        if (fetches == 2) now = now.add(const Duration(seconds: 4));
        return http.Response(
          jsonEncode({
            'messages': [
              for (var n = 0; n < 10; n++) envelope('page${fetches}_$n', n),
            ],
            'cursor': 'page$fetches',
          }),
          200,
        );
      }),
    );
    await expectLater(
      relay.fetchBounded(
        'PRIVATE_RECIPIENT',
        execution,
        priorityEnvelopeId: 'PRIVATE_ABSENT',
      ),
      throwsA(
        isA<InboundStopped>().having(
          (e) => e.status,
          'status',
          InboundRunStatus.deadlineReached,
        ),
      ),
    );
    expect(fetches, 2);
  });
}
