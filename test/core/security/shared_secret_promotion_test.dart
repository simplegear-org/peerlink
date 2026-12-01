// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/security/shared_secret_promotion.dart';
import 'package:peerlink/core/security/secret_store.dart';

class _Store implements SecretStore {
  final values = <String, String>{};
  bool locked = false;
  bool failWrite = false;
  int writes = 0;
  @override
  Future<String?> read(String key) async {
    if (locked) throw StateError('Protected data unavailable');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrite) throw StateError('Keychain unavailable');
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async =>
      throw StateError('Deletion forbidden');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Store source;
  late _Store destination;
  const keys = {
    'peerlink.database.key.v1',
    'peerlink.media.key.v1',
    'peerlink.identity.signing.ed25519',
    'peerlink.identity.agreement.x25519',
    'peerlink.identity.installation.id.v1',
    'peerlink.peer_identity.v1.synthetic',
  };
  Future<void> run() => SharedSecretPromotion(
    source: source,
    destination: destination,
  ).promote(requiredKeys: keys);
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('shared-secrets-');
    await ApplicationPersistence.initialize(directory: directory);
    source = _Store();
    destination = _Store();
    for (final key in keys) {
      source.values[key] = 'synthetic-$key';
    }
  });
  tearDown(() async {
    ApplicationPersistence.resetForTesting();
    await directory.delete(recursive: true);
  });
  test(
    'per-item promotion preserves identity and restart is idempotent',
    () async {
      final identity = Map.of(source.values);
      await run();
      await run();
      expect(destination.values, identity);
      expect(source.values, identity);
      expect(destination.writes, keys.length);
    },
  );
  test('BFU fails closed, AFU recovery preserves existing identity', () async {
    source.locked = true;
    await expectLater(run(), throwsStateError);
    expect(destination.writes, 0);
    source.locked = false;
    await run();
    expect(destination.values, source.values);
  });
  test(
    'missing entitlement or locked shared Keychain never becomes absence',
    () async {
      destination.locked = true;
      await expectLater(run(), throwsStateError);
      expect(destination.writes, 0);
      expect(source.values.length, keys.length);
    },
  );
  test('missing required identity denies before any promotion', () async {
    source.values.remove('peerlink.identity.signing.ed25519');
    await expectLater(run(), throwsStateError);
    expect(destination.writes, 0);
  });
  test('conflicting identity is not overwritten', () async {
    destination.values['peerlink.identity.signing.ed25519'] = 'different';
    await expectLater(run(), throwsStateError);
    expect(destination.writes, 0);
  });
  test(
    'partial promotion failure keeps every private item and can resume',
    () async {
      destination.failWrite = true;
      await expectLater(run(), throwsStateError);
      expect(source.values.length, keys.length);
      destination.failWrite = false;
      await run();
      expect(destination.values, source.values);
    },
  );
  test('aggregate group key export remains forbidden', () async {
    await expectLater(
      SharedSecretPromotion(
        source: source,
        destination: destination,
      ).promote(requiredKeys: {'peerlink.group_keys'}),
      throwsArgumentError,
    );
    expect(destination.writes, 0);
  });
}
