import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_service_paths.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:sqlite3/sqlite3.dart';
import '../../support/sqlcipher_fault_vfs.dart';

class MemorySecrets implements SecretStore {
  final values = <String, String>{};
  int writes = 0;
  String? failure;
  bool badReadBack = false;
  @override
  Future<String?> read(String key) async {
    if (failure == 'read') throw StateError('Platform unavailable');
    return badReadBack && writes > 0 ? null : values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (failure == 'write') throw StateError('Platform unavailable');
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late MemorySecrets secrets;
  Directory? vfsCode;
  setUpAll(() async => vfsCode = await SqlcipherFaultVfs.compile());
  tearDownAll(() async => vfsCode?.delete(recursive: true));
  Future<String> prepare({bool foreground = true}) => CanonicalDatabase.prepare(
    root: root,
    secrets: secrets,
    foreground: foreground,
  );
  File target() => File('${root.path}/${CanonicalDatabase.relativePath}');
  File source() => File('${root.path}/sqlite/peerlink_chat.sqlite');

  Database seed() {
    source().parent.createSync(recursive: true);
    final db = sqlite3.open(source().path);
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA wal_autocheckpoint = 0');
    db.execute(
      'CREATE TABLE history (id INTEGER PRIMARY KEY, payload TEXT, bytes BLOB)',
    );
    db.execute('CREATE INDEX history_payload ON history(payload)');
    db.execute('CREATE TABLE audit (id INTEGER)');
    db.execute(
      'CREATE TRIGGER audit_history AFTER INSERT ON history BEGIN INSERT INTO audit VALUES (NEW.id); END',
    );
    db.execute('PRAGMA user_version = 4');
    db.execute('INSERT INTO history VALUES (1, ?, ?)', [
      'private text',
      Uint8List.fromList([0, 255, 7]),
    ]);
    return db;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canonical-db-test-');
    secrets = MemorySecrets();
    await ApplicationPersistence.initialize(
      directory: Directory('${root.path}/secure_storage'),
    );
  });
  tearDown(() async {
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
    await root.delete(recursive: true);
  });

  test(
    'SQLCipher provider, WAL export, version, rows, blobs and triggers survive promotion',
    () async {
      final old = seed();
      expect(File('${source().path}-wal').lengthSync(), greaterThan(0));
      final key = await prepare();
      old.close();
      expect(source().existsSync(), isFalse);
      expect(File('${source().path}-wal').existsSync(), isFalse);
      final encrypted = sqlite3.open(target().path);
      try {
        CanonicalDatabase.configure(encrypted, key);
        expect(encrypted.select('PRAGMA user_version').single.values.first, 4);
        expect(
          encrypted.select('SELECT * FROM history').single['payload'],
          'private text',
        );
        expect(encrypted.select('SELECT * FROM history').single['bytes'], [
          0,
          255,
          7,
        ]);
        encrypted.execute("INSERT INTO history VALUES (2, 'next', NULL)");
        expect(
          encrypted.select('SELECT count(*) AS n FROM audit').single['n'],
          2,
        );
      } finally {
        encrypted.close();
      }
      final unkeyed = sqlite3.open(target().path);
      try {
        expect(
          () => unkeyed.select('SELECT * FROM sqlite_master'),
          throwsA(isA<SqliteException>()),
        );
      } finally {
        unkeyed.close();
      }
      expect(
        String.fromCharCodes(target().readAsBytesSync()),
        isNot(contains('private text')),
      );
      expect(await prepare(foreground: false), key);
      expect(secrets.writes, 1);
    },
  );

  for (final scenario in [
    (
      name: 'stage creation',
      kind: 1,
      method: 1,
      code: 14,
      reason: DiagnosticReason.databaseFailure,
    ),
    (
      name: 'encrypted export main write',
      kind: 1,
      method: 2,
      code: 13,
      reason: DiagnosticReason.storageFull,
    ),
    (
      name: 'encrypted export journal write',
      kind: 3,
      method: 2,
      code: 13,
      // sqlcipher_export may wrap an inner FULL as SQLITE_ERROR. Do not
      // misclassify that public engine result as known OS ENOSPC.
      reason: DiagnosticReason.databaseFailure,
    ),
    (
      name: 'encrypted export journal sync',
      kind: 3,
      method: 3,
      code: 1034,
      reason: DiagnosticReason.databaseFailure,
    ),
  ]) {
    test('native VFS ${scenario.name} preserves legacy source and key', () async {
      seed().close();
      final stage =
          '${root.resolveSymbolicLinksSync()}/${CanonicalDatabase.relativePath}.stage';
      final vfs = SqlcipherFaultVfs.install(vfsCode!, stage);
      try {
        vfs.arm(
          kind: scenario.kind,
          method: scenario.method,
          code: scenario.code,
        );
        Object? caught;
        try {
          await prepare();
        } catch (error) {
          caught = error;
        }
        expect(vfs.hits, 1);
        expect(caught, isA<StateError>());
        expect(classifyDiagnosticError(caught!), scenario.reason);
        expect(caught.toString(), isNot(contains(stage)));
        final key = secrets.values[CanonicalDatabase.keyName]!;
        expect(caught.toString(), isNot(contains(key)));
        expect(target().existsSync(), false);
        expect(
          File(
            '${root.path}/${CanonicalDatabase.readinessMarker}',
          ).existsSync(),
          false,
        );
        expect(source().existsSync(), true);
        vfs.disarm();
        final legacy = sqlite3.open(source().path);
        try {
          expect(
            legacy.select('SELECT payload FROM history').single['payload'],
            'private text',
          );
          expect(
            legacy.select('PRAGMA integrity_check').single.values.first,
            'ok',
          );
        } finally {
          legacy.close();
        }
        final writes = secrets.writes;
        expect(await prepare(), key);
        expect(await prepare(), key);
        expect(secrets.writes, writes);
        final encrypted = sqlite3.open(target().path);
        try {
          CanonicalDatabase.configure(encrypted, key);
          expect(
            encrypted.select('SELECT payload FROM history').single['payload'],
            'private text',
          );
          expect(
            encrypted.select('PRAGMA integrity_check').single.values.first,
            'ok',
          );
          expect(encrypted.select('PRAGMA cipher_integrity_check'), isEmpty);
          expect(encrypted.select('PRAGMA foreign_key_check'), isEmpty);
        } finally {
          encrypted.close();
        }
      } finally {
        vfs.disarm();
        vfs.dispose();
      }
    });
  }

  test('headless cannot initialize keys or migrate legacy data', () async {
    seed().close();
    await expectLater(prepare(foreground: false), throwsStateError);
    expect(secrets.writes, 0);
    expect(target().existsSync(), isFalse);
    expect(source().existsSync(), isTrue);
  });

  test(
    'platform failure and failed key read-back preserve plaintext source',
    () async {
      seed().close();
      for (final failure in ['read', 'write']) {
        secrets.failure = failure;
        await expectLater(prepare(), throwsStateError);
        expect(target().existsSync(), isFalse);
        expect(source().existsSync(), isTrue);
      }
      secrets.failure = null;
      secrets.badReadBack = true;
      await expectLater(prepare(), throwsStateError);
      expect(target().existsSync(), isFalse);
      secrets.badReadBack = false;
      await prepare();
      expect(source().existsSync(), isFalse);
    },
  );

  test(
    'missing/malformed/wrong keys never regenerate over ciphertext or stage',
    () async {
      final key = await prepare();
      final original = target().readAsBytesSync();
      for (final replacement in [
        null,
        '',
        'bad',
        List.filled(64, '0').join(),
      ]) {
        if (replacement == null) {
          secrets.values.clear();
        } else {
          secrets.values[CanonicalDatabase.keyName] = replacement;
        }
        await expectLater(prepare(), throwsStateError);
        expect(target().readAsBytesSync(), original);
        expect(secrets.writes, 1);
      }
      secrets.values[CanonicalDatabase.keyName] = key;
      await prepare();
      target().renameSync('${target().path}.stage');
      secrets.values.clear();
      await expectLater(prepare(), throwsStateError);
      expect(secrets.writes, 1);
    },
  );

  test(
    'interrupted stage is rebuilt; promotion cleanup resumes without import',
    () async {
      seed().close();
      final backup = source().readAsBytesSync();
      secrets.values[CanonicalDatabase.keyName] = List.filled(64, '1').join();
      target().parent.createSync(recursive: true);
      File('${target().path}.stage').writeAsStringSync('interrupted');
      await prepare();
      source().writeAsBytesSync(
        backup,
      ); // death after rename, before source deletion
      await expectLater(prepare(foreground: false), throwsStateError);
      await prepare();
      expect(source().existsSync(), isFalse);
      expect(secrets.writes, 0);
    },
  );

  test(
    'corrupt source and conflicting cleanup source fail without deletion',
    () async {
      seed().close();
      final key = await prepare();
      source().writeAsStringSync('corrupt');
      await expectLater(prepare(), throwsA(isA<SqliteException>()));
      expect(source().readAsStringSync(), 'corrupt');
      final encrypted = sqlite3.open(target().path);
      try {
        CanonicalDatabase.configure(encrypted, key);
        expect(
          encrypted.select('SELECT count(*) AS n FROM history').single['n'],
          1,
        );
      } finally {
        encrypted.close();
      }
    },
  );

  test(
    'Drift encrypted foreground/headless overlap preserves messages and unread ledger',
    () async {
      // This test intentionally uses independent connections to the same file
      // to exercise foreground/headless overlap within a single test isolate.
      final previousWarningSetting =
          driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      addTearDown(() {
        driftRuntimeOptions.dontWarnAboutMultipleDatabases =
            previousWarningSetting;
      });
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final key = await prepare();
      final a = ChatDatabase(
        directory: target().parent.path,
        encryptionKey: key,
      );
      final b = ChatDatabase(
        directory: target().parent.path,
        encryptionKey: key,
      );
      try {
        await a.upsertChatSummary('peer', {'name': 'peer'});
        await Future.wait(
          List.generate(
            100,
            (i) => (i.isEven ? a : b).upsertMessage({
              'peerId': 'peer',
              'id': 'm$i',
              'timestamp': DateTime(
                2026,
                1,
                1,
              ).add(Duration(seconds: i)).toIso8601String(),
              'text': 'private $i',
              'incoming': true,
              'isRead': false,
            }),
          ),
        );
        expect(await a.unreadMessagesCount(), 100);
        expect(
          (await b
                  .customSelect('SELECT count(*) AS n FROM chat_messages')
                  .getSingle())
              .read<int>('n'),
          100,
        );
      } finally {
        await a.close();
        await b.close();
      }
      final raw = String.fromCharCodes(target().readAsBytesSync());
      expect(raw, isNot(contains('private')));
    },
  );

  test(
    'historical SQLite copies become validated encrypted recovery evidence',
    () async {
      seed().close();
      final history = File('${root.path}.old/sqlite/peerlink_chat.sqlite');
      history.parent.createSync(recursive: true);
      source().copySync(history.path);
      try {
        final key = await CanonicalDatabase.prepare(
          root: root,
          secrets: secrets,
          foreground: true,
          historicalDatabasePaths: [history.path],
        );
        expect(history.existsSync(), isFalse);
        final archive = sqlite3.open(
          '${root.path}/database/recovery/source-0.sqlite',
        );
        try {
          CanonicalDatabase.configure(archive, key);
          expect(
            archive.select('SELECT COUNT(*) AS n FROM history').single['n'],
            1,
          );
        } finally {
          archive.close();
        }
        expect(
          await CanonicalDatabase.prepare(
            root: root,
            secrets: secrets,
            foreground: false,
            historicalDatabasePaths: [history.path],
          ),
          key,
        );
      } finally {
        await history.parent.parent.delete(recursive: true);
      }
    },
  );

  test(
    'missing promoted DB and orphan source sidecars fail without deletion',
    () async {
      final key = await prepare();
      final original = target().readAsBytesSync();
      target().deleteSync();
      await expectLater(prepare(), throwsStateError);
      expect(target().existsSync(), isFalse);
      expect(secrets.writes, 1);
      target().writeAsBytesSync(original);
      source().parent.createSync(recursive: true);
      File('${source().path}-wal').writeAsStringSync('orphan plaintext');
      await expectLater(prepare(foreground: false), throwsStateError);
      await expectLater(prepare(), throwsStateError);
      expect(
        File('${source().path}-wal').readAsStringSync(),
        'orphan plaintext',
      );
      expect(target().readAsBytesSync(), original);
      expect(secrets.values[CanonicalDatabase.keyName], key);
    },
  );

  for (final suffix in ['-wal', '-shm', '-journal']) {
    for (final location in ['canonical', 'legacy', 'historical', 'archive']) {
      test(
        'orphan $location $suffix preserves bytes and blocks fresh open',
        () async {
          final historical = File(
            '${root.path}/old/sqlite/peerlink_chat.sqlite',
          );
          final main = switch (location) {
            'canonical' => target(),
            'legacy' => source(),
            'historical' => historical,
            _ => File('${root.path}/database/recovery/source-0.sqlite'),
          };
          if (location == 'archive') {
            seed().close();
            historical.parent.createSync(recursive: true);
            source().copySync(historical.path);
          }
          main.parent.createSync(recursive: true);
          final sidecar = File('${main.path}$suffix');
          final bytes = Uint8List.fromList([7, 0, 255, 19]);
          sidecar.writeAsBytesSync(bytes, flush: true);
          for (final foreground in [false, true, true]) {
            await expectLater(
              CanonicalDatabase.prepare(
                root: root,
                secrets: secrets,
                foreground: foreground,
                historicalDatabasePaths: [historical.path],
              ),
              throwsStateError,
            );
            expect(sidecar.readAsBytesSync(), bytes);
            expect(main.existsSync(), isFalse);
            expect(target().existsSync(), isFalse);
            expect(secrets.writes, 0);
            if (location == 'archive') {
              expect(historical.existsSync(), isTrue);
            }
          }
        },
      );
    }
  }

  test(
    'real committed WAL without its main file is preserved on retry',
    () async {
      final writer = seed();
      final wal = File('${source().path}-wal');
      final committed = wal.readAsBytesSync();
      expect(committed, isNotEmpty);
      source().deleteSync();
      try {
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(prepare(), throwsStateError);
          expect(wal.readAsBytesSync(), committed);
          expect(source().existsSync(), isFalse);
          expect(target().existsSync(), isFalse);
          expect(secrets.writes, 0);
        }
      } finally {
        writer.close();
      }
    },
  );

  test(
    'active legacy WAL reader blocks promotion; retry preserves all rows',
    () async {
      final old = seed();
      final snapshot = sqlite3.open(source().path);
      try {
        snapshot.execute('BEGIN');
        snapshot.select('SELECT * FROM history');
        old.execute("INSERT INTO history VALUES (2, 'new WAL row', NULL)");
        await expectLater(prepare(), throwsStateError);
        expect(target().existsSync(), isFalse);
        expect(source().existsSync(), isTrue);
        expect(File('${source().path}-wal').lengthSync(), greaterThan(0));
        snapshot.execute('ROLLBACK');
        final key = await prepare();
        final db = sqlite3.open(target().path);
        try {
          CanonicalDatabase.configure(db, key);
          expect(db.select('SELECT COUNT(*) AS n FROM history').single['n'], 2);
        } finally {
          db.close();
        }
      } finally {
        snapshot.close();
        old.close();
      }
    },
  );

  test(
    'Android relocates an existing cache root, preserves bytes and rejects ambiguity',
    () async {
      final support = Directory('${root.path}/files')..createSync();
      final old = Directory('${root.path}/cache/.peerlink')
        ..createSync(recursive: true);
      File(
        '${old.path}/sqlite/peerlink_chat.sqlite',
      ).parent.createSync(recursive: true);
      File(
        '${old.path}/sqlite/peerlink_chat.sqlite',
      ).writeAsStringSync('existing');
      final destination = await StorageServicePaths.resolveAndroidRoot(
        support: support,
        legacyRoots: [old, old],
        foreground: true,
      );
      expect(destination.path, '${support.path}/peerlink');
      expect(
        File(
          '${destination.path}/sqlite/peerlink_chat.sqlite',
        ).readAsStringSync(),
        'existing',
      );
      expect(old.existsSync(), isFalse);
      destination.renameSync(old.path);
      final other = Directory('${root.path}/other/secure_storage')
        ..createSync(recursive: true);
      await expectLater(
        StorageServicePaths.resolveAndroidRoot(
          support: support,
          legacyRoots: [old, other.parent],
          foreground: true,
        ),
        throwsStateError,
      );
      expect(old.existsSync(), isTrue);
      final headlessRoot = await StorageServicePaths.resolveAndroidRoot(
        support: support,
        legacyRoots: [old],
        foreground: false,
      );
      expect(headlessRoot.existsSync(), isFalse);
    },
  );

  test(
    'storage disposal closes the keyed worker and reopens without key recreation',
    () async {
      final storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      await ChatDatabaseService.instance.upsertChatSummary('peer', {
        'name': 'peer',
      });
      final writes = secrets.writes;
      await storage.dispose();
      expect(ChatDatabaseService.isInitialized, isFalse);
      expect(() => storage.getSettings().get('key'), throwsStateError);
      final reopened = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await reopened.initLightweight();
      await storage.dispose(); // old owner must not close a new owner's worker
      expect(ChatDatabaseService.isInitialized, isTrue);
      expect(
        await ChatDatabaseService.instance.getChatSummaryAsJson('peer'),
        isNotNull,
      );
      expect(secrets.writes, writes);
      await reopened.dispose();
      expect(ChatDatabaseService.isInitialized, isFalse);
    },
  );
}
