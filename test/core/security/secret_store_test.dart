import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/secure_storage_platform_options.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/legacy_secret_migration.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:sqlite3/sqlite3.dart';

class _FaultyPlatform extends Fake implements FlutterSecureStorage {
  final values = <String, String>{};
  String? failOperation;
  bool ignoreWrite = false;
  int writes = 0;

  @override
  dynamic noSuchMethod(Invocation call) {
    final operation = switch (call.memberName) {
      #read => 'read',
      #write => 'write',
      #delete => 'delete',
      _ => throw StateError('Unexpected platform operation'),
    };
    final key = call.namedArguments[#key] as String;
    if (operation == failOperation) {
      final error = PlatformException(code: 'locked_or_unavailable');
      return operation == 'read'
          ? Future<String?>.error(error)
          : Future<void>.error(error);
    }
    if (operation == 'read') return Future<String?>.value(values[key]);
    if (operation == 'write') {
      writes++;
      if (!ignoreWrite) values[key] = call.namedArguments[#value] as String;
    } else {
      values.remove(key);
    }
    return Future<void>.value();
  }
}

void main() {
  late Directory root;
  late _FaultyPlatform platform;
  late PlatformSecretStore secrets;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('peerlink-secret-test-');
    platform = _FaultyPlatform();
    secrets = PlatformSecretStore(storage: platform);
    await StorageService.resetForTesting();
    await ApplicationPersistence.initialize(directory: root);
  });
  tearDown(() async {
    await StorageService.resetForTesting();
    await root.delete(recursive: true);
  });

  test(
    'identity and peer stores propagate failures without filesystem writes',
    () async {
      final identity = SecureIdentityKeyStore(secrets: secrets);
      final peer = SecurePeerIdentityStore(secrets: secrets);
      for (final operation in ['read', 'write', 'delete']) {
        platform.failOperation = operation;
        final future = switch (operation) {
          'read' => identity.read('secret'),
          'write' => identity.write('secret', 'private material'),
          _ => identity.delete('secret'),
        };
        await expectLater(future, throwsA(isA<PlatformException>()));
      }
      platform.failOperation = 'write';
      await expectLater(
        peer.write('peer', 'bundle'),
        throwsA(isA<PlatformException>()),
      );
      platform.failOperation = 'read';
      await expectLater(peer.read('peer'), throwsA(isA<PlatformException>()));
      expect(await root.list().toList(), isEmpty);
      platform.failOperation = null;
      await identity.write('secret', 'private material');
      expect(await identity.read('secret'), 'private material');
      expect(await root.list().toList(), isEmpty);
    },
  );

  test('secure absence never reads an existing plaintext fallback', () async {
    await File(
      '${root.path}/secret.json',
    ).writeAsString('legacy private material');
    expect(await secrets.read('secret'), isNull);
    expect(
      await File('${root.path}/secret.json').readAsString(),
      'legacy private material',
    );
  });

  test(
    'identity initialization does not generate or write on read failure',
    () async {
      platform.failOperation = 'read';
      final identity = IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      );
      await expectLater(
        identity.initialize(),
        throwsA(isA<PlatformException>()),
      );
      expect(platform.writes, 0);
    },
  );

  test('empty secret is corruption rather than key absence', () async {
    platform.values['key'] = '';
    await expectLater(secrets.read('key'), throwsStateError);
    await expectLater(secrets.write('key', ''), throwsArgumentError);
    expect(platform.writes, 0);
  });

  test(
    'verified identity bundle propagates durable trust write failures',
    () async {
      final identity = IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      );
      await identity.initialize();
      final sessions = SessionManager(
        identity: identity,
        crypto: SessionCrypto(),
        signatures: SignatureService(),
        peerIdentityStore: SecurePeerIdentityStore(secrets: secrets),
      );
      platform.failOperation = 'write';
      await expectLater(
        sessions.trustPeerIdentityBundleV3(identity.identityBundleV3Json),
        throwsA(isA<PlatformException>()),
      );
      platform.failOperation = null;
      expect(
        await sessions.trustPeerIdentityBundleV3(identity.identityBundleV3Json),
        isTrue,
      );
      expect(
        await sessions.trustPeerIdentityBundleV3({'peerId': 'invalid'}),
        isFalse,
      );
    },
  );

  test(
    'cold verified bundle reuses durable pin under read-only Keychain',
    () async {
      final identity = IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      );
      await identity.initialize();
      SessionManager sessions() => SessionManager(
        identity: identity,
        crypto: SessionCrypto(),
        signatures: SignatureService(),
        peerIdentityStore: SecurePeerIdentityStore(secrets: secrets),
      );
      await sessions().trustPeerIdentityBundleV3(identity.identityBundleV3Json);
      final before = Map.of(platform.values);
      final writes = platform.writes;
      platform.failOperation = 'write';
      final cold = sessions();
      expect(
        await cold.trustPeerIdentityBundleV3(identity.identityBundleV3Json),
        true,
      );
      expect(await cold.establishOfflineSession(identity.nodeId), true);
      final ciphertext = await cold.encrypt(
        identity.nodeId,
        utf8.encode('synthetic text'),
      );
      expect(
        utf8.decode(await cold.decrypt(identity.nodeId, ciphertext)),
        'synthetic text',
      );
      expect(platform.values, before);
      expect(platform.writes, writes);
      platform.failOperation = 'read';
      await expectLater(
        sessions().trustPeerIdentityBundleV3(identity.identityBundleV3Json),
        throwsA(isA<PlatformException>()),
      );
      expect(platform.values, before);
      expect(platform.writes, writes);
    },
  );

  test(
    'failed or malformed group secret load never exposes writable state',
    () async {
      await StorageService.resetForTesting();
      var storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await ApplicationPersistence.initialize(
        directory: Directory('${root.path}/secure_storage'),
      );
      await CanonicalDatabase.prepare(
        root: root,
        secrets: secrets,
        foreground: true,
      );
      await storage.init();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      final initialWrites = platform.writes;
      platform.failOperation = 'read';
      await expectLater(
        storage.initLightweight(),
        throwsA(isA<PlatformException>()),
      );
      expect(
        () => storage.getGroupKeys().put('key', 'value'),
        throwsStateError,
      );
      platform.failOperation = null;
      platform.values['peerlink.group_keys'] = '[]';
      await expectLater(storage.init(), throwsStateError);
      expect(() => storage.getGroupKeys().get('key'), throwsStateError);
      expect(platform.writes, initialWrites);
      platform.values['peerlink.group_keys'] = '{private key content';
      await expectLater(
        storage.init(),
        throwsA(
          predicate<Object>(
            (error) =>
                error is StateError &&
                !error.toString().contains('private key content'),
          ),
        ),
      );
    },
  );

  test('mutable file API refuses security keys', () async {
    for (final key in [
      'peerlink.media.key',
      'peerlink.database.key',
      'peerlink.group_keys',
      IdentityService.signingKeyStorageKey,
    ]) {
      await expectLater(
        CanonicalApplicationState().writeBox(key, 'secret'),
        throwsArgumentError,
      );
      expect(await File('${root.path}/$key.json').exists(), isFalse);
    }
  });

  test(
    'foreground legacy promotion validates before deleting and is restart safe',
    () async {
      final file = File(
        '${root.path}/${IdentityService.installIdStorageKey}.json',
      );
      await file.writeAsString('stable-installation-id');
      final migration = LegacySecretMigration(
        directory: root,
        secrets: secrets,
      );
      await expectLater(migration.run(foreground: false), throwsStateError);
      platform.failOperation = 'write';
      await expectLater(
        migration.run(foreground: true),
        throwsA(isA<PlatformException>()),
      );
      expect(await file.exists(), isTrue);
      platform.failOperation = null;
      platform.ignoreWrite = true;
      await expectLater(migration.run(foreground: true), throwsStateError);
      expect(await file.exists(), isTrue);
      platform.ignoreWrite = false;
      await migration.run(foreground: true);
      expect(
        await secrets.read(IdentityService.installIdStorageKey),
        'stable-installation-id',
      );
      expect(await file.exists(), isFalse);
      final writes = platform.writes;
      await migration.run(foreground: true);
      expect(platform.writes, writes);
    },
  );

  test(
    'conflicting identity copies block migration without replacing either',
    () async {
      final key = IdentityService.installIdStorageKey;
      platform.values[key] = 'secure-identity';
      final file = File('${root.path}/$key.json');
      await file.writeAsString('file-identity');
      await expectLater(
        LegacySecretMigration(
          directory: root,
          secrets: secrets,
        ).run(foreground: true),
        throwsStateError,
      );
      expect(platform.values[key], 'secure-identity');
      expect(await file.readAsString(), 'file-identity');
    },
  );

  test(
    'obsolete account metadata preserves platform-first authority',
    () async {
      final key = IdentityService.accountIdentityStorageKey;
      platform.values[key] = '{"accountId":"same","membershipVersion":2}';
      final file = File('${root.path}/$key.json');
      await file.writeAsString('{"accountId":"same","membershipVersion":1}');
      await LegacySecretMigration(
        directory: root,
        secrets: secrets,
      ).run(foreground: true);
      expect(
        platform.values[key],
        '{"accountId":"same","membershipVersion":2}',
      );
      expect(platform.writes, 0);
      expect(await file.exists(), isFalse);
    },
  );

  test('group secret migration, concurrent commits and rotation failure', () async {
    // Reinitialize mutable persistence under the same root used by StorageService.
    await StorageService.resetForTesting();
    final legacy = File('${root.path}/secure_storage/peerlink.group_keys.json');
    await legacy.parent.create(recursive: true);
    final key = base64Encode(List<int>.filled(32, 7));
    await legacy.writeAsString(
      jsonEncode({
        'peerlink.group_key.v2.old': key,
        'peerlink.group_key_version.v2.old': 1,
      }),
    );
    final first = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await expectLater(first.initLightweight(), throwsStateError);
    await first.init();
    expect(await legacy.exists(), isFalse);
    final second = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await second.initLightweight();
    await Future.wait([
      first.getGroupKeys().putAll({
        'peerlink.group_key.v2.first': key,
        'peerlink.group_key_version.v2.first': 1,
      }),
      second.getGroupKeys().putAll({
        'peerlink.group_key.v2.second': key,
        'peerlink.group_key_version.v2.second': 1,
      }),
    ]);
    expect(await secrets.read('peerlink.group_keys'), isNull);
    expect(
      await second.getGroupKeys().readLatest('peerlink.group_key.v2.first'),
      key,
    );
    expect(
      await first.getGroupKeys().readLatest('peerlink.group_key.v2.second'),
      key,
    );
    final groups = GroupKeyService.forSecretStateBox(first.getGroupKeys());
    await groups.initialize();
    final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
    CanonicalDatabase.configure(
      db,
      (await secrets.read(CanonicalDatabase.keyName))!,
    );
    db.execute(
      "CREATE TRIGGER reject_group_key BEFORE INSERT ON group_key_history BEGIN SELECT RAISE(ABORT,'synthetic disk full'); END",
    );
    db.close();
    await expectLater(groups.rotateGroupKey('old'), throwsStateError);
    expect(groups.keyForGroup('old'), key);
    expect(groups.keyVersionForGroup('old'), 1);
    expect(await legacy.exists(), isFalse);
    expect(
      (await root.list(recursive: true).toList())
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .map((f) => f.uri.pathSegments.last),
      isNot(contains('peerlink.group_keys.json')),
    );
  });

  test('platform policy preserves first unlock and disables Android reset', () {
    expect(
      peerLinkIOSStorageOptions.toMap()['accessibility'],
      'first_unlock_this_device',
    );
    expect(peerLinkSecureStorage.aOptions.toMap()['resetOnError'], 'false');
  });
}
