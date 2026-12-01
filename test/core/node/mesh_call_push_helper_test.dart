import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/node/mesh_call_push_helper.dart';
import 'package:peerlink/core/push/push_api_client.dart';
import 'package:peerlink/core/push/push_delivery_check_service.dart';
import 'package:peerlink/core/push/push_event_factory.dart';
import 'package:peerlink/core/push/push_event_service.dart';
import 'package:peerlink/core/push/push_runtime_metadata_builder.dart';
import 'package:peerlink/core/runtime/push_token_service.dart';
import 'package:peerlink/core/runtime/server_availability.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/identity_service.dart';

void main() {
  late Directory tempDir;
  late StorageService storage;
  late IdentityService identity;
  late PushTokenService tokens;
  late _FakePushApiClient api;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('peerlink_mesh_push_test_');
    storage = StorageService();
    await storage.initForTesting(rootDirectory: tempDir);
    identity = IdentityService(keyStore: _MemoryIdentityKeyStore());
    await identity.initialize();
    tokens = PushTokenService(storage: storage);
    await tokens.saveFcmToken('test-fcm-token');
    api = _FakePushApiClient(failingEndpoint: Uri.parse('https://failed.test'));
  });

  tearDown(() async {
    await StorageService.resetForTesting();
    await tempDir.delete(recursive: true);
  });

  test(
    'runs self-check for a registered endpoint when another endpoint fails',
    () async {
      final healthy = Uri.parse('https://healthy.test');
      final helper = _helper(
        identity: identity,
        tokens: tokens,
        storage: storage,
        api: api,
        endpoints: <Uri>[Uri.parse('https://failed.test'), healthy],
      );

      await expectLater(
        helper.registerPushDeviceToken('test-fcm-token', force: true),
        throwsA(isA<StateError>()),
      );

      expect(
        api.registeredEndpoints,
        containsAll(<Uri>[Uri.parse('https://failed.test'), healthy]),
      );
      expect(api.selfCheckEndpoints, <Uri>[healthy]);
    },
  );

  test('push event stops after the first accepted endpoint', () async {
    final first = Uri.parse('https://healthy.test');
    final second = Uri.parse('https://standby.test');
    final service = PushEventService(
      identity: identity,
      pushApiClient: api,
      resolvePushBaseUris: () => <Uri>[first, second],
      pushBearerToken: () => null,
      log: (_) {},
    );

    await service.send(
      const PushEventDraft(
        recipientUserIds: <String>['recipient-peer'],
        payload: <String, dynamic>{
          'type': 'group_members_update',
          'wakeUpOnly': true,
        },
      ),
      logLabel: 'test push',
    );

    expect(api.eventEndpoints, <Uri>[first]);
  });

  test('push routing skips unhealthy endpoint before request', () async {
    final unhealthy = Uri.parse('https://peerlink.club:445');
    final healthy = Uri.parse('https://tangash.org');
    final observations = <ServerAvailability>[];
    final service = PushEventService(
      identity: identity,
      pushApiClient: api,
      resolvePushBaseUris: () => <Uri>[unhealthy, healthy],
      routedPushBaseUris: () => <Uri>[healthy],
      reportAvailability: (_, availability) => observations.add(availability),
      pushBearerToken: () => null,
      log: (_) {},
    );

    await service.send(
      const PushEventDraft(
        recipientUserIds: <String>['recipient-peer'],
        payload: <String, dynamic>{'type': 'message'},
      ),
      logLabel: 'availability routing',
    );

    expect(api.eventEndpoints, <Uri>[healthy]);
    expect(observations.single.isAvailable, isTrue);
  });
}

MeshCallPushHelper _helper({
  required IdentityService identity,
  required PushTokenService tokens,
  required StorageService storage,
  required _FakePushApiClient api,
  required List<Uri> endpoints,
}) {
  return MeshCallPushHelper(
    identity: identity,
    pushApiClient: api,
    pushTokens: tokens,
    resolvePushBaseUris: () => endpoints,
    pushBearerToken: () => null,
    pushEventFactory: const PushEventFactory(),
    pushEventService: PushEventService(
      identity: identity,
      pushApiClient: api,
      resolvePushBaseUris: () => endpoints,
      pushBearerToken: () => null,
      log: (_) {},
    ),
    pushRuntimeMetadataBuilder: PushRuntimeMetadataBuilder(
      connectedBootstrapServers: () => const <String>[],
      activeBootstrapServer: () => null,
      relayServerStatuses: () => const [],
      activePushBaseUris: () => endpoints,
      turnServers: () => const [],
      isTurnServerHealthy: (_) => false,
      connectedTargetBootstrapServersForPeer: (_) => const <String>[],
      healthyOrderedTurnServerConfigs: () => const [],
      log: (_) {},
    ),
    deliveryCheck: PushDeliveryCheckService(
      identity: identity,
      storage: storage,
      api: api,
    ),
    platformName: () => 'android',
    callerDisplayName: () => null,
    log: (_) {},
  );
}

class _FakePushApiClient extends PushApiClient {
  _FakePushApiClient({required this.failingEndpoint});

  final Uri failingEndpoint;
  final registeredEndpoints = <Uri>[];
  final selfCheckEndpoints = <Uri>[];
  final eventEndpoints = <Uri>[];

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
    eventEndpoints.add(baseUri);
    if (baseUri == failingEndpoint) throw StateError('endpoint unavailable');
  }

  @override
  Future<void> registerDevice({
    required Uri baseUri,
    required IdentityService identity,
    required String userId,
    required String deviceId,
    required String messageToken,
    required String messageProvider,
    String? voipToken,
    required String platform,
    required String appVersion,
    String? bearerToken,
  }) async {
    registeredEndpoints.add(baseUri);
    if (baseUri == failingEndpoint) throw StateError('endpoint unavailable');
  }

  @override
  Future<void> requestEncryptedSelfCheck({
    required Uri baseUri,
    required IdentityService identity,
    required String token,
    required String messageProvider,
    required String checkId,
    required String ephemeralPublicKey,
    required String ciphertext,
    required int expiresAt,
    String? bearerToken,
  }) async {
    selfCheckEndpoints.add(baseUri);
  }
}

class _MemoryIdentityKeyStore implements IdentityKeyStore {
  final Map<String, String> _values = <String, String>{};

  @override
  Future<void> delete(String key) async => _values.remove(key);

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }
}
