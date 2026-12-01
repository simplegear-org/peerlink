// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/bounded_relay_http_transport.dart';
import 'package:peerlink/core/relay/relay_http_transport.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  test('Runner deadline aborts Relay ACK and blocks a late dispatch', () async {
    final records = <String>[];
    final diagnostic = DiagnosticLogger(
      console: (_) {},
      file: records.add,
      enabled: (_) => true,
    ).context().forProcess(DiagnosticProcessRole.androidWorker);
    final execution = InboundExecution(
      deadline: DateTime.now().add(const Duration(milliseconds: 80)),
      cancellation: InboundCancellation(),
      diagnostic: diagnostic,
      isNse: false,
      limits: const InboundLimits(
        finishReserve: Duration.zero,
        minimumOperationTime: Duration(milliseconds: 1),
      ),
    );
    final aborted = Completer<void>();
    var requests = 0;
    final client = MockClient.streaming((request, _) async {
      requests++;
      await (request as http.Abortable).abortTrigger;
      aborted.complete();
      throw http.RequestAbortedException();
    });
    final transport = RelayHttpTransport(httpClient: client, log: (_) {});
    final uri = Uri.parse('https://private-endpoint.test/relay/ack');
    Future<http.Response?> ack() => execution.run(
      () => transport.sendPost(
        uri,
        body: 'private-control-data',
        timeout: const Duration(seconds: 10),
      ),
    );
    await expectLater(
      ack(),
      throwsA(
        anyOf(
          isA<InboundStopped>(),
          isA<TimeoutException>(),
          isA<http.RequestAbortedException>(),
        ),
      ),
    );
    await aborted.future;
    await expectLater(ack(), throwsA(isA<InboundStopped>()));
    expect(requests, 1);
    final events = records.map((line) => jsonDecode(line) as Map).toList();
    expect(events, isNotEmpty);
    expect(events.map((event) => event['operation_id']).toSet(), {
      diagnostic.operationId,
    });
    expect(events.map((event) => event['run_id']).toSet(), {diagnostic.runId});
    expect(events.map((event) => event['process_role']).toSet(), {
      'android_worker',
    });
    expect(records.join(), isNot(contains('private-')));
    client.close();
  });

  test(
    'locally aborted request records timeout without stopping execution',
    () async {
      final logs = <String>[];
      final execution = InboundExecution(
        deadline: DateTime.now().add(const Duration(seconds: 10)),
        cancellation: InboundCancellation(),
        diagnostic: DiagnosticLogger(
          console: (_) {},
          file: logs.add,
          enabled: (_) => true,
        ).context(),
      );
      final client = MockClient.streaming((request, _) async {
        await (request as http.Abortable).abortTrigger;
        throw http.RequestAbortedException();
      });
      final transport = BoundedRelayHttpTransport(
        parent: RelayHttpTransport(httpClient: client, log: (_) {}),
        execution: execution,
        endpointSlot: (_) => 2,
      );
      await expectLater(
        transport.sendGet(
          Uri.parse('https://PRIVATE.test/health'),
          timeout: const Duration(milliseconds: 20),
        ),
        throwsA(
          anyOf(isA<http.RequestAbortedException>(), isA<TimeoutException>()),
        ),
      );
      execution.check();
      final events = logs
          .map((line) => jsonDecode(line) as Map)
          .where((r) => r['event_code'] == 'RELAY_ATTEMPT')
          .toList();
      expect(events.map((r) => r['result']), ['start', 'failed']);
      expect(events.last['reason_code'], 'network_timeout');
      expect(events.last['endpoint_slot'], 'relay-2');
      expect(logs.join(), isNot(contains('PRIVATE')));
      client.close();
    },
  );
  final uri = Uri.parse('https://relay.test/relay/fetch');
  InboundExecution context({int maxBytes = 20}) => InboundExecution(
    deadline: DateTime.now().add(const Duration(seconds: 10)),
    cancellation: InboundCancellation(),
    limits: InboundLimits(maxBytes: maxBytes),
  );
  BoundedRelayHttpTransport transport(
    http.Client client,
    InboundExecution execution,
  ) => BoundedRelayHttpTransport(
    parent: RelayHttpTransport(httpClient: client, log: (_) {}),
    execution: execution,
  );

  test('streams within cumulative replica body budget', () async {
    final execution = context();
    final client = MockClient.streaming(
      (_, _) async => http.StreamedResponse(
        Stream.fromIterable([
          [1, 2, 3],
          [4, 5],
        ]),
        200,
      ),
    );
    final bounded = transport(client, execution);
    expect(
      (await bounded.sendGet(
        uri,
        timeout: const Duration(seconds: 5),
      ))!.bodyBytes,
      [1, 2, 3, 4, 5],
    );
    expect(execution.receivedBytes, 5);
    await bounded.sendGet(uri, timeout: const Duration(seconds: 5));
    expect(execution.receivedBytes, 10);
  });
  test(
    'unknown-length overflow cancels stream before retaining excess chunk',
    () async {
      var cancelled = false;
      final stream = StreamController<List<int>>(
        onCancel: () {
          cancelled = true;
        },
      );
      final execution = context(maxBytes: 3);
      final client = MockClient.streaming(
        (_, _) async => http.StreamedResponse(stream.stream, 200),
      );
      final response = transport(
        client,
        execution,
      ).sendGet(uri, timeout: const Duration(seconds: 5));
      final assertion = expectLater(response, throwsA(isA<InboundStopped>()));
      stream.add([1, 2]);
      stream.add([3, 4]);
      await assertion;
      expect(execution.receivedBytes, 2);
      expect(cancelled, true);
      await stream.close();
    },
  );
  test('content length rejected before body allocation', () async {
    final client = MockClient.streaming(
      (_, _) async =>
          http.StreamedResponse(const Stream.empty(), 200, contentLength: 100),
    );
    final execution = context();
    await expectLater(
      transport(
        client,
        execution,
      ).sendGet(uri, timeout: const Duration(seconds: 5)),
      throwsA(isA<InboundStopped>()),
    );
    expect(execution.receivedBytes, 0);
  });
  test(
    'cancel during streaming aborts request and keeps shared client usable',
    () async {
      final entered = Completer<void>();
      final aborted = Completer<void>();
      final stream = StreamController<List<int>>();
      var requests = 0;
      final client = MockClient.streaming((request, _) async {
        requests++;
        if (requests > 1) {
          return http.StreamedResponse(const Stream.empty(), 200);
        }
        (request as http.Abortable).abortTrigger!.then(
          (_) => aborted.complete(),
        );
        entered.complete();
        return http.StreamedResponse(stream.stream, 200);
      });
      final execution = context();
      final response = transport(
        client,
        execution,
      ).sendGet(uri, timeout: const Duration(seconds: 5));
      final assertion = expectLater(response, throwsA(isA<InboundStopped>()));
      await entered.future;
      await Future<void>.delayed(Duration.zero);
      execution.cancellation.cancel();
      await assertion;
      await aborted.future;
      await transport(
        client,
        context(),
      ).sendGet(uri, timeout: const Duration(seconds: 5));
      expect(requests, 2);
      await stream.close();
    },
  );

  test(
    'bounded HttpRelayClient reuses routing with at most three candidates',
    () async {
      final calls = <Uri>[];
      final client = MockClient((request) async {
        calls.add(request.url);
        return http.Response(
          request.url.path == '/health'
              ? '{}'
              : '{"messages":[],"cursor":null}',
          200,
        );
      });
      final relay = HttpRelayClient(
        servers: [
          'https://one.test',
          'https://two.test',
          'https://three.test',
          'https://four.test',
        ],
        httpClient: client,
      );
      final batch = await relay.fetchBounded(
        'receiver',
        context(maxBytes: 1024),
      );
      expect(batch.hadSuccessfulServer, true);
      final fetches = calls.where((uri) => uri.path == '/relay/fetch').toList();
      expect(fetches.length, lessThanOrEqualTo(3));
      expect(fetches, isNotEmpty);
      expect(
        fetches.every((uri) => uri.queryParameters['limit'] == '10'),
        true,
      );
    },
  );
  test('cancelled health probe cannot start a late fetch', () async {
    final execution = context(maxBytes: 1024);
    var fetches = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/health') {
        execution.cancellation.cancel();
      } else {
        fetches++;
      }
      return http.Response('{}', 200);
    });
    final relay = HttpRelayClient(
      servers: ['https://one.test', 'https://two.test'],
      httpClient: client,
    );
    await expectLater(
      relay.fetchBounded('receiver', execution),
      throwsA(isA<InboundStopped>()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(fetches, 0);
  });
}
