import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/push/push_api_client.dart';
import 'package:peerlink/core/push/push_delivery_check_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/identity_service.dart';

void main() {
  late Directory tempDir;
  late StorageService storage;
  late IdentityService identity;
  late _FakePushApiClient api;
  late PushDeliveryCheckService service;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('peerlink_delivery_check_');
    storage = StorageService();
    await storage.initForTesting(rootDirectory: tempDir);
    identity = IdentityService(keyStore: _MemoryIdentityKeyStore());
    await identity.initialize();
    api = _FakePushApiClient();
    service = PushDeliveryCheckService(
      identity: identity,
      storage: storage,
      api: api,
    );
  });

  tearDown(() async {
    await StorageService.resetForTesting();
    await tempDir.delete(recursive: true);
  });

  test(
    'verifies a matching opaque self-check and persists its origin',
    () async {
      final server = Uri.parse('https://push.example');
      await service.request(
        server: server,
        token: 'device-token',
        provider: 'fcm',
      );

      expect(await service.consume(api.payload), isTrue);
      expect(
        storage.getSettings().get('push_delivery_verified.${server.origin}'),
        isA<int>(),
      );
    },
  );

  test('does not verify a malformed opaque self-check', () async {
    final server = Uri.parse('https://push.example');
    await service.request(
      server: server,
      token: 'device-token',
      provider: 'fcm',
    );
    final malformed = Map<String, dynamic>.from(api.payload)
      ..['ciphertext'] = 'not-base64';

    expect(await service.consume(malformed), isTrue);
    expect(
      storage.getSettings().get('push_delivery_verified.${server.origin}'),
      isNull,
    );
  });

  test('consumes an unknown opaque self-check without verifying it', () async {
    expect(
      await service.consume(<String, dynamic>{
        'type': 'push_self_check_v1',
        'checkId': 'unknown',
      }),
      isTrue,
    );
    expect(
      storage.getSettings().get('push_delivery_verified.https://push.example'),
      isNull,
    );
  });
}

class _FakePushApiClient extends PushApiClient {
  Map<String, dynamic> payload = <String, dynamic>{};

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
    payload = <String, dynamic>{
      'type': 'push_self_check_v1',
      'checkId': checkId,
      'ephemeralPublicKey': ephemeralPublicKey,
      'ciphertext': ciphertext,
      'expiresAt': expiresAt.toString(),
    };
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
