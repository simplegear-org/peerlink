import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/push/push_api_client.dart';
import 'package:peerlink/core/push/push_event_factory.dart';
import 'package:peerlink/core/push/push_event_service.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/infrastructure_routing_service.dart';
import 'package:peerlink/core/runtime/server_availability.dart';
import 'package:peerlink/core/runtime/server_availability_service.dart';
import 'package:peerlink/core/security/identity_service.dart';

class _MemoryIdentityKeyStore implements IdentityKeyStore {
  final Map<String, String> _values = <String, String>{};

  @override
  Future<void> delete(String key) async => _values.remove(key);

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;
}

class _PushApi extends PushApiClient {
  _PushApi(this.failingEndpoint);

  final Uri? failingEndpoint;
  final List<Uri> calls = <Uri>[];

  @override
  Future<void> sendPushEvent({
    required Uri baseUri,
    required IdentityService identity,
    required String senderUserId,
    required List<String> recipientUserIds,
    required Map<String, dynamic> payload,
    Map<String, dynamic>? notification,
    PushDeliveryOptions delivery = const PushDeliveryOptions(),
    String? bearerToken,
  }) async {
    calls.add(baseUri);
    if (baseUri == failingEndpoint) throw StateError('connection_reset');
  }
}

void main() {
  late IdentityService identity;

  setUp(() async {
    identity = IdentityService(keyStore: _MemoryIdentityKeyStore());
    await identity.initialize();
  });

  test(
    'known-dead Push is skipped before a healthy candidate is called',
    () async {
      final dead = Uri.parse('https://dead.push');
      final healthy = Uri.parse('https://healthy.push');
      final availability = ServerAvailabilityService();
      availability.reconcileConfigured(
        serverType: InfrastructureServerType.push,
        configuredEndpoints: [dead.toString(), healthy.toString()],
      );
      for (var index = 0; index < 2; index++) {
        availability.observe(
          serverType: InfrastructureServerType.push,
          endpoint: dead.toString(),
          availability: ServerAvailability.unavailable(error: 'timeout'),
          source: 'test',
        );
      }
      availability.observe(
        serverType: InfrastructureServerType.push,
        endpoint: healthy.toString(),
        availability: ServerAvailability.available(),
        source: 'test',
      );
      final routing = InfrastructureRoutingService(availability: availability);
      final api = _PushApi(null);
      final service = PushEventService(
        identity: identity,
        pushApiClient: api,
        resolvePushBaseUris: () =>
            throw StateError('raw config must not be used'),
        routedPushBaseUris: () => routing
            .getCandidates(
              InfrastructureServerType.push,
              const InfrastructureRoutingContext(
                operation: InfrastructureOperation.pushEvent,
                replicationPolicy: RoutingReplicationPolicy(
                  requiredSuccesses: 1,
                  maxTargets: 2,
                ),
              ),
            )
            .candidates
            .map((candidate) => Uri.parse(candidate.endpoint))
            .toList(growable: false),
        reportAvailability: (endpoint, result) => availability.observe(
          serverType: InfrastructureServerType.push,
          endpoint: endpoint.toString(),
          availability: result,
          source: 'push_event',
        ),
        pushBearerToken: () => null,
        log: (_) {},
      );

      await service.send(_draft(), logLabel: 'regression');

      expect(api.calls, [healthy]);
    },
  );

  test(
    'Push failure downgrades health and retries only the next candidate',
    () async {
      final first = Uri.parse('https://first.push');
      final second = Uri.parse('https://second.push');
      final availability = ServerAvailabilityService();
      availability.reconcileConfigured(
        serverType: InfrastructureServerType.push,
        configuredEndpoints: [first.toString(), second.toString()],
      );
      final routing = InfrastructureRoutingService(availability: availability);
      final api = _PushApi(first);
      final service = PushEventService(
        identity: identity,
        pushApiClient: api,
        resolvePushBaseUris: () => const <Uri>[],
        routedPushBaseUris: () => routing
            .getCandidates(
              InfrastructureServerType.push,
              const InfrastructureRoutingContext(
                operation: InfrastructureOperation.pushEvent,
                replicationPolicy: RoutingReplicationPolicy(
                  requiredSuccesses: 1,
                  maxTargets: 2,
                ),
              ),
            )
            .candidates
            .map((candidate) => Uri.parse(candidate.endpoint))
            .toList(growable: false),
        reportAvailability: (endpoint, result) => availability.observe(
          serverType: InfrastructureServerType.push,
          endpoint: endpoint.toString(),
          availability: result,
          source: 'push_event',
        ),
        pushBearerToken: () => null,
        log: (_) {},
      );

      await service.send(_draft(), logLabel: 'regression');

      expect(api.calls, [first, second]);
      expect(
        availability
            .lookup(InfrastructureServerType.push, first.toString())!
            .state,
        InfrastructureServerState.degraded,
      );
      expect(
        availability
            .lookup(InfrastructureServerType.push, second.toString())!
            .state,
        InfrastructureServerState.healthy,
      );
    },
  );

  test('two of three Relay writes produce exact receipt replicas', () async {
    final client = HttpRelayClient(
      servers: const <String>[
        'https://relay-one.example',
        'https://relay-two.example',
        'https://relay-dead.example',
      ],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('', 200);
        if (request.url.path == '/relay/store') {
          return request.url.host == 'relay-dead.example'
              ? http.Response('offline', 503)
              : http.Response('', 200);
        }
        return http.Response('unexpected', 500);
      }),
    );

    final receipt = await client.store(_envelope());

    expect(receipt.quorumSatisfied, isTrue);
    expect(receipt.successfulRelayIds, <String>[
      'https://relay-one.example',
      'https://relay-two.example',
    ]);
    expect(receipt.failedRelayReasons.keys, ['https://relay-dead.example']);
  });

  test('all unavailable Relays fail without a false receipt', () async {
    final client = HttpRelayClient(
      servers: const <String>['https://relay-dead.example'],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('offline', 503);
        return http.Response('unexpected', 500);
      }),
    );

    await expectLater(
      client.store(_envelope()),
      throwsA(isA<RelayUnavailableException>()),
    );
  });
}

PushEventDraft _draft() => const PushEventDraft(
  recipientUserIds: <String>['recipient'],
  payload: <String, dynamic>{'type': 'message'},
);

RelayEnvelope _envelope() => RelayEnvelope(
  id: 'message-1',
  from: 'alice',
  to: 'bob',
  timestampMs: 1,
  ttlSeconds: 60,
  payload: Uint8List.fromList(<int>[1]),
  signature: Uint8List.fromList(<int>[2]),
  senderSigningPublicKey: Uint8List.fromList(<int>[3]),
);
