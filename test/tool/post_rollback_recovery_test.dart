import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../tool/post_rollback_recovery.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory container;
  late Directory root;
  late Directory source;
  late _Secrets secrets;
  late PostRollbackRecovery recovery;

  File old(String path) => File('${source.path}/$path');
  Database archive() {
    final db = sqlite3.open(
      '${root.path}/${PostRollbackRecovery.archiveRelativePath}',
    );
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  setUp(() async {
    container = await Directory.systemTemp.createTemp('rollback-recovery-');
    root = Directory('${container.path}/Library/Application Support/peerlink');
    source = Directory('${container.path}/tmp/.peerlink');
    secrets = _Secrets();
    final storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await storage.init();
    await ChatDatabaseService.instance.upsertMessage({
      'peerId': 'fixture',
      'id': 'current',
      'text': 'Current private history',
      'timestamp': DateTime.utc(2026).toIso8601String(),
    });
    await storage.dispose();
    await ApplicationPersistence.initialize(
      directory: Directory('${root.path}/secure_storage'),
    );
    for (final path in [
      'sqlite/peerlink_chat.sqlite',
      'sqlite/peerlink_chat.sqlite-wal',
      'media/fixture/photo.jpg',
      'secure_storage/peerlink.identity.signing.ed25519.json',
      'secure_storage/peerlink.settings.json',
    ]) {
      await old(path).parent.create(recursive: true);
      await old(path).writeAsString(
        path.startsWith('secure_storage/')
            ? 'Исторические секреты'
            : 'Rollback private bytes $path',
      );
    }
    recovery = PostRollbackRecovery(root: root, secrets: secrets);
  });

  tearDown(() async {
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
    await container.delete(recursive: true);
  });

  test(
    'preserves ciphertext and platform-only secrets, then ordinary startup works',
    () async {
      final activePath = '${root.path}/${CanonicalDatabase.relativePath}';
      final activeBefore = await File(activePath).readAsBytes();
      final originalKey = secrets.values[CanonicalDatabase.keyName];
      final result = await recovery.run();
      expect(result['status'], 'PASS');
      expect(result['chat_messages'], 1);
      expect(result['archived_files'], 5);
      expect(await source.exists(), isFalse);
      expect(await File(activePath).readAsBytes(), activeBefore);
      expect(secrets.values[CanonicalDatabase.keyName], originalKey);
      final db = archive();
      try {
        final rows = db.select('SELECT * FROM recovery_files');
        expect(rows.where((row) => row['bytes'] != null).length, 3);
        for (final row in rows.where((row) => row['secret_slot'] != null)) {
          expect(row['bytes'], isNull);
          expect(
            utf8.decode(
              base64Decode(secrets.values['${row['secret_slot']}.0']!),
            ),
            'Исторические секреты',
          );
          expect(row['size'], utf8.encode('Исторические секреты').length);
        }
        expect(
          db.select('SELECT phase FROM recovery_phase').single['phase'],
          'complete',
        );
      } finally {
        db.close();
      }
      expect(
        String.fromCharCodes(
          await File(
            '${root.path}/${PostRollbackRecovery.archiveRelativePath}',
          ).readAsBytes(),
        ),
        isNot(contains('Rollback private bytes')),
      );
      expect((await recovery.run())['status'], 'PASS');
      final reopened = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      try {
        await reopened.init();
        final rows = await ChatDatabaseService.instance.getMessagesPageAsJson(
          'fixture',
          0,
          10,
        );
        expect(rows.single['text'], 'Current private history');
      } finally {
        await reopened.dispose();
      }
    },
  );

  test(
    'crash after independent archive verification leaves sources and retry completes',
    () async {
      await expectLater(
        recovery.run(afterArchive: () => throw StateError('simulated crash')),
        throwsStateError,
      );
      expect(await old('media/fixture/photo.jpg').exists(), isTrue);
      final db = archive();
      try {
        expect(
          db.select('SELECT phase FROM recovery_phase').single['phase'],
          'archived',
        );
      } finally {
        db.close();
      }
      expect((await recovery.run())['status'], 'PASS');
    },
  );

  test(
    'missing or wrong existing key never creates a replacement or deletes sources',
    () async {
      final key = secrets.values.remove(CanonicalDatabase.keyName)!;
      await expectLater(recovery.run(), throwsStateError);
      secrets.values[CanonicalDatabase.keyName] = List.filled(64, '0').join();
      await expectLater(recovery.run(), throwsStateError);
      expect(await old('media/fixture/photo.jpg').exists(), isTrue);
      expect(
        await File(
          '${root.path}/${PostRollbackRecovery.archiveRelativePath}',
        ).exists(),
        isFalse,
      );
      secrets.values[CanonicalDatabase.keyName] = key;
    },
  );

  test(
    'changed original or missing platform evidence blocks cleanup on retry',
    () async {
      await expectLater(
        recovery.run(afterArchive: () => throw StateError('simulated crash')),
        throwsStateError,
      );
      await old('media/fixture/photo.jpg').writeAsString('changed');
      await expectLater(recovery.run(), throwsStateError);
      expect(await old('media/fixture/photo.jpg').readAsString(), 'changed');
      expect(await old('sqlite/peerlink_chat.sqlite').exists(), isTrue);
      final slot = secrets.values.keys.firstWhere(
        (key) => key.startsWith('peerlink.recovery.rollback.v1.'),
      );
      secrets.values.remove(slot);
      await expectLater(recovery.run(), throwsStateError);
      expect(
        await old('secure_storage/peerlink.settings.json').exists(),
        isTrue,
      );
    },
  );

  test('unknown files and links are preserved and block recovery', () async {
    final unknown = old('unknown.bin');
    await unknown.writeAsString('unclassified');
    await expectLater(recovery.run(), throwsStateError);
    expect(await old('sqlite/peerlink_chat.sqlite').exists(), isTrue);
    await unknown.delete();
    await Link('${source.path}/media/link').create('${container.path}/Library');
    await expectLater(recovery.run(), throwsStateError);
    expect(await old('sqlite/peerlink_chat.sqlite').exists(), isTrue);
  });

  test(
    'recreated v2 source conflicts with retained v4 archive; explicit recovery restores startup',
    () async {
      await old('sqlite/peerlink_chat.sqlite').delete();
      await old('sqlite/peerlink_chat.sqlite-wal').delete();
      final legacy = sqlite3.open(old('sqlite/peerlink_chat.sqlite').path);
      legacy.execute(
        'CREATE TABLE rollback_messages (id INTEGER PRIMARY KEY, text TEXT)',
      );
      legacy.execute(
        "INSERT INTO rollback_messages VALUES (1, 'rollback message')",
      );
      legacy.execute('PRAGMA user_version=2');
      legacy.close();
      final retainedPath = '${root.path}/database/recovery/source-0.sqlite';
      await File(retainedPath).parent.create(recursive: true);
      final retained = sqlite3.open(retainedPath);
      CanonicalDatabase.configure(
        retained,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      retained.execute(
        'CREATE TABLE historical_messages (id INTEGER PRIMARY KEY)',
      );
      retained.execute('PRAGMA user_version=4');
      retained.close();
      final retainedBytes = await File(retainedPath).readAsBytes();
      final failed = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      try {
        await expectLater(
          failed.init(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              'Historical database requires foreground encryption',
            ),
          ),
        );
      } finally {
        await failed.dispose();
      }
      await ApplicationPersistence.initialize(
        directory: Directory('${root.path}/secure_storage'),
      );
      expect((await recovery.run())['status'], 'PASS');
      expect(await File(retainedPath).readAsBytes(), retainedBytes);
      final normal = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      try {
        await normal.init();
      } finally {
        await normal.dispose();
      }
    },
  );

  test(
    'large mixed settings survive Keychain chunking and interrupted unlink',
    () async {
      final value = List.filled(20000, 'С').join();
      await old('secure_storage/peerlink.settings.json').writeAsString(value);
      await expectLater(
        recovery.run(
          afterDelete: () => throw StateError('simulated unlink crash'),
        ),
        throwsStateError,
      );
      expect((await recovery.run())['status'], 'PASS');
      final db = archive();
      try {
        final row = db
            .select(
              "SELECT secret_slot,size,bytes FROM recovery_files WHERE path='secure_storage/peerlink.settings.json'",
            )
            .single;
        final bytes = <int>[];
        for (
          var offset = 0;
          offset < (row['size'] as int);
          offset += PostRollbackRecovery.secretChunkBytes
        ) {
          bytes.addAll(
            base64Decode(
              secrets
                  .values['${row['secret_slot']}.${offset ~/ PostRollbackRecovery.secretChunkBytes}']!,
            ),
          );
        }
        expect(utf8.decode(bytes), value);
        expect(row['bytes'], isNull);
      } finally {
        db.close();
      }
    },
  );
}
