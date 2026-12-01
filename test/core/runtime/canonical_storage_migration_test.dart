// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/storage_service_paths.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:sqlite3/sqlite3.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  final reads = <String>[];
  @override
  Future<String?> read(String key) async {
    reads.add(key);
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Secrets secrets;
  late StorageService storage;
  File source(String relative) => File('${root.path}/$relative');
  StorageService create({void Function(String)? observer}) => StorageService(
    secretStore: secrets,
    rootDirectoryResolver: () async => root,
    migrationPhaseObserver: observer,
  );
  Database database() {
    final db = sqlite3.open(source(CanonicalDatabase.relativePath).path);
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  CanonicalStorageMigration migration() => CanonicalStorageMigration(
    root: root,
    key: secrets.values[CanonicalDatabase.keyName]!,
    secrets: secrets,
    historicalRoots: [Directory('${root.path}.pre-migration-v1')],
  );
  setUp(() async {
    root = await Directory.systemTemp.createTemp('canonical-upgrade-');
    secrets = _Secrets();
    source('sqlite/peerlink_chat.sqlite').parent.createSync(recursive: true);
    await ChatDatabaseService.initializePlaintextForTesting(
      directory: source('sqlite/peerlink_chat.sqlite').parent.path,
    );
    await ChatDatabaseService.instance.getAllChatSummariesAsJson();
    source('media/peer/old.jpg').parent.createSync(recursive: true);
    source('media/peer/old.jpg').writeAsBytesSync([1, 2, 3]);
    await ChatDatabaseService.instance.customStatement(
      'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
      [
        'message',
        'peer',
        1,
        jsonEncode({
          'id': 'message',
          'peerId': 'peer',
          'timestamp': 1,
          'incoming': false,
          'fileName': 'old.jpg',
          'fileSizeBytes': 3,
          'localFilePath': source('media/peer/old.jpg').path,
        }),
      ],
    );
    await ChatDatabaseService.resetForTesting();
    source(
      'secure_storage/peerlink.settings.json',
    ).parent.createSync(recursive: true);
    source(
      'secure_storage/peerlink.settings.json',
    ).writeAsStringSync(jsonEncode({'theme': 'dark'}));
    source(
      'secure_storage/peerlink.identity.private_key.json',
    ).writeAsStringSync('fixture-key');
    storage = create();
  });
  tearDown(() async {
    await storage.dispose();
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
    await root.delete(recursive: true);
    final backup = Directory('${root.path}.pre-migration-v1');
    if (await backup.exists()) await backup.delete(recursive: true);
  });

  for (final phase in [
    'database_prepared',
    'inventory',
    'staging',
    'before_media_write',
    'after_media_write',
    'before_media_commit',
    'after_media_commit',
    'media_encrypted',
    'references_migrated',
    'before_media_source_unlink',
    'after_media_source_unlink',
    'validation',
    'canonical_promoted',
    'legacy_cleanup',
    'media_source_deleted',
    'source_deleted',
    'recovery_snapshot_deleted',
    'before_complete',
    'complete',
  ]) {
    test(
      'interrupted $phase resumes without empty history or repeated import',
      () async {
        storage = create(
          observer: (value) {
            if (value == phase) throw StateError('simulated process death');
          },
        );
        await expectLater(storage.init(), throwsStateError);
        expect(() => storage.getSettings().get('theme'), throwsStateError);
        if (['inventory', 'staging'].contains(phase)) {
          expect(source('sqlite/peerlink_chat.sqlite').existsSync(), isTrue);
          expect(
            source('secure_storage/peerlink.settings.json').existsSync(),
            isTrue,
          );
          expect(source('media/peer/old.jpg').existsSync(), isTrue);
        }
        await storage.dispose();
        storage = create();
        if (phase != 'complete') {
          await expectLater(storage.initLightweight(), throwsStateError);
          await storage.dispose();
          storage = create();
        }
        await storage.init();
        expect(migration().phase, 'complete');
        expect(storage.getSettings().get('theme'), 'dark');
        expect(source('sqlite/peerlink_chat.sqlite').existsSync(), isFalse);
        expect(
          source('secure_storage/peerlink.settings.json').existsSync(),
          isFalse,
        );
        expect(
          source(
            'secure_storage/peerlink.identity.private_key.json',
          ).existsSync(),
          isFalse,
        );
        expect(source('media/peer/old.jpg').existsSync(), isFalse);
        final db = database();
        final row = db.select('SELECT payload_json FROM chat_messages').single;
        final path =
            (jsonDecode(row['payload_json'] as String) as Map)['localFilePath']
                as String;
        expect(
          db.select('SELECT count(*) AS n FROM media_objects').single['n'],
          1,
        );
        expect(
          Directory(
            '${root.path}/media/objects',
          ).listSync(recursive: true).whereType<File>(),
          hasLength(1),
        );
        expect(
          db.select(
            'SELECT 1 FROM media_gc g LEFT JOIN media_objects o ON o.id=g.media_id WHERE o.id IS NULL',
          ),
          isEmpty,
        );
        db.close();
        expect(File((await storage.openMedia(path))!).readAsBytesSync(), [
          1,
          2,
          3,
        ]);
        await storage.getSettings().put('theme', 'light');
        await storage.dispose();
        storage = create();
        await storage.initLightweight();
        expect(storage.getSettings().get('theme'), 'light');
        await storage.dispose();
        storage = create();
        await storage.init();
        expect(storage.getSettings().get('theme'), 'light');
      },
    );
  }

  test('shared source commits both message references before unlink', () async {
    final legacy = sqlite3.open(source('sqlite/peerlink_chat.sqlite').path);
    final original =
        legacy
                .select('SELECT payload_json FROM chat_messages')
                .single['payload_json']
            as String;
    final second = Map<String, dynamic>.from(jsonDecode(original) as Map)
      ..['id'] = 'second';
    legacy.execute(
      'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
      ['second', 'peer', 2, jsonEncode(second)],
    );
    legacy.close();
    var observed = false;
    storage = create(
      observer: (phase) {
        if (phase != 'before_media_source_unlink') return;
        observed = true;
        final db = database();
        expect(
          db
              .select(
                'SELECT count(DISTINCT media_id) n FROM message_attachments',
              )
              .single['n'],
          1,
        );
        expect(
          db
              .select(
                'SELECT count(*) n FROM message_attachments WHERE media_id IS NOT NULL',
              )
              .single['n'],
          2,
        );
        expect(source('media/peer/old.jpg').existsSync(), isTrue);
        db.close();
      },
    );
    await storage.init();
    expect(observed, isTrue);
    expect(source('media/peer/old.jpg').existsSync(), isFalse);
    expect(source('database/recovery').existsSync(), isFalse);
    final db = database();
    expect(
      db.select(
        'SELECT 1 FROM canonical_storage_sources WHERE cleaned=0 OR evidence IS NOT NULL',
      ),
      isEmpty,
    );
    expect(
      db.select('SELECT 1 FROM canonical_storage_sources WHERE kind=?', [
        'media_inventory',
      ]),
      hasLength(1),
    );
    db.close();
  });

  test(
    'sole orphan media is encrypted without blocking unrelated history',
    () async {
      final orphan = source('media/peer/orphan.bin')
        ..writeAsBytesSync([8, 9, 10]);
      await storage.init();
      expect(orphan.existsSync(), isFalse);
      expect(migration().phase, 'complete');
      final db = database();
      final id = db
          .select(
            "SELECT media_id FROM media_references WHERE owner='_migration_recovery'",
          )
          .single['media_id'];
      db.close();
      expect(
        await File((await storage.openMedia('media:v2:$id'))!).readAsBytes(),
        [8, 9, 10],
      );
      await storage.dispose();
      storage = create();
      await storage.init();
      expect(
        await File((await storage.openMedia('media:v2:$id'))!).readAsBytes(),
        [8, 9, 10],
      );
    },
  );

  test(
    'source mutation after frozen inventory blocks the next file unlink',
    () async {
      final other = source('media/peer/second.jpg')
        ..writeAsBytesSync([4, 5, 6]);
      final legacy = sqlite3.open(source('sqlite/peerlink_chat.sqlite').path);
      legacy.execute(
        'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
        [
          'other',
          'peer',
          2,
          jsonEncode({
            'id': 'other',
            'peerId': 'peer',
            'fileName': 'second.jpg',
            'localFilePath': other.path,
          }),
        ],
      );
      legacy.close();
      String? changed;
      storage = create(
        observer: (phase) {
          if (phase != 'media_source_deleted' || changed != null) return;
          final db = database();
          final pending = db.select(
            "SELECT source FROM canonical_storage_sources WHERE kind='media_pending' AND cleaned=0 LIMIT 1",
          );
          if (pending.isNotEmpty) {
            changed = pending.single['source'] as String;
            File(changed!).writeAsBytesSync([99]);
          }
          db.close();
        },
      );
      await expectLater(storage.init(), throwsStateError);
      expect(changed, isNotNull);
      expect(File(changed!).readAsBytesSync(), [99]);
      expect(migration().phase, isNot('complete'));
    },
  );

  test(
    'malformed message rows are quarantined while valid history completes',
    () async {
      final legacy = sqlite3.open(source('sqlite/peerlink_chat.sqlite').path);
      for (final payload in ['PRIVATE_CANARY{', '[1,2,3]']) {
        legacy.execute(
          'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
          [payload, 'peer', 2, payload],
        );
      }
      legacy.close();
      await storage.init();
      expect(migration().phase, 'complete');
      final db = database();
      expect(
        db.select('SELECT message_id FROM chat_messages').single['message_id'],
        'message',
      );
      expect(
        db.select('SELECT 1 FROM canonical_migration_skipped_content'),
        hasLength(2),
      );
      db.close();
      await storage.dispose();
      storage = create();
      await storage.init();
      expect(migration().phase, 'complete');
    },
  );

  test('resume old release orphan checkpoint assigns recovery ownership', () async {
    source('media/peer/orphan.bin').writeAsBytesSync([8, 9, 10]);
    var interrupted = false;
    storage = create(
      observer: (phase) {
        if (phase != 'references_migrated' || interrupted) return;
        final db = database();
        try {
          if (db
              .select(
                "SELECT 1 FROM media_references WHERE owner='_migration_recovery'",
              )
              .isEmpty) {
            return;
          }
          db.execute(
            "DELETE FROM media_references WHERE owner='_migration_recovery'",
          );
          interrupted = true;
        } finally {
          db.close();
        }
        throw StateError('old release stopped before orphan ownership');
      },
    );
    await expectLater(storage.init(), throwsStateError);
    expect(interrupted, isTrue);
    await storage.dispose();
    storage = create();
    await storage.init();
    expect(migration().phase, 'complete');
    final db = database();
    expect(db.select('SELECT 1 FROM media_objects'), hasLength(2));
    expect(
      db.select('SELECT 1 FROM media_legacy_sources WHERE cleaned=0'),
      isEmpty,
    );
    final id = db
        .select(
          "SELECT media_id FROM media_references WHERE owner='_migration_recovery'",
        )
        .single['media_id'];
    db.close();
    expect(
      await File((await storage.openMedia('media:v2:$id'))!).readAsBytes(),
      [8, 9, 10],
    );
  });

  test(
    'historical recovery reference retires after durable domain ownership',
    () async {
      var injected = false;
      storage = create(
        observer: (phase) {
          if (phase != 'references_migrated' || injected) return;
          injected = true;
          final db = database();
          final id = db.select('SELECT id FROM media_objects').single['id'];
          db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
            '_migration_recovery',
            'picker:historical',
            id,
            '',
            'recovery_evidence',
          ]);
          db.close();
        },
      );
      await storage.init();
      final db = database();
      expect(
        db.select(
          "SELECT 1 FROM media_references WHERE owner='_migration_recovery'",
        ),
        isEmpty,
      );
      expect(
        db
            .select(
              'SELECT count(*) n FROM message_attachments WHERE media_id IS NOT NULL',
            )
            .single['n'],
        1,
      );
      db.close();
    },
  );

  test(
    'late unaccounted source keeps final gate closed without purge',
    () async {
      storage = create(
        observer: (phase) {
          if (phase == 'legacy_cleanup') {
            source('late-unique.bin').writeAsBytesSync([42]);
          }
        },
      );
      await expectLater(storage.init(), throwsStateError);
      expect(source('late-unique.bin').readAsBytesSync(), [42]);
      expect(migration().phase, 'legacy_cleanup');
      expect(() => storage.getSettings().get('theme'), throwsStateError);
    },
  );

  test(
    'headless denies before keys and public mutation while migration is pending',
    () async {
      secrets.reads.clear();
      await expectLater(storage.initLightweight(), throwsStateError);
      expect(secrets.reads, isEmpty);
      await expectLater(
        storage.getSettings().put('theme', 'changed'),
        throwsStateError,
      );
      await expectLater(
        storage.getSettings().readLatest('theme'),
        throwsStateError,
      );
      expect(source('sqlite/peerlink_chat.sqlite').existsSync(), isTrue);
    },
  );

  test(
    'unindexed media stage cannot hide beneath the canonical objects root',
    () async {
      final stage = source('media/objects/unknown.stage');
      storage = create(
        observer: (phase) {
          if (phase == 'legacy_cleanup') stage.writeAsBytesSync([42]);
        },
      );
      await expectLater(storage.init(), throwsStateError);
      expect(stage.readAsBytesSync(), [42]);
      expect(migration().phase, 'legacy_cleanup');
    },
  );

  test(
    'missing native certificate is repaired from complete without migration',
    () async {
      await storage.init();
      await storage.dispose();
      final certificate = source(CanonicalStorageMigration.nativeReadinessPath);
      expect(certificate.readAsStringSync(), 'complete');
      certificate.deleteSync();
      storage = create();
      secrets.reads.clear();
      await expectLater(storage.initLightweight(), throwsStateError);
      expect(secrets.reads, isEmpty);
      await storage.dispose();
      final phases = <String>[];
      storage = create(observer: phases.add);
      await storage.init();
      expect(phases, isEmpty);
      expect(certificate.readAsStringSync(), 'complete');
      expect(storage.getSettings().get('theme'), 'dark');
    },
  );

  test(
    'completed runtime never reads or reimports a recreated legacy media path',
    () async {
      await storage.init();
      final stale = source('media/peer/not-migrated.jpg')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync([99]);
      expect(await storage.openMedia(stale.path), isNull);
      expect(
        await storage.recoverMediaFromLegacy(
          peerId: 'peer',
          messageId: 'not',
          fileName: 'migrated.jpg',
          previousPath: stale.path,
        ),
        isNull,
      );
      expect(stale.readAsBytesSync(), [99]);
      final db = database();
      expect(db.select('SELECT count(*) n FROM media_objects').single['n'], 1);
      db.close();
    },
  );

  test('unknown historical source reports safe relative diagnostic', () async {
    final backup = Directory('${root.path}.pre-migration-v1')..createSync();
    final unknown = File('${backup.path}/unknown/runtime.marker')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('recovery');
    Object? failure;
    try {
      await storage.init();
    } catch (error) {
      failure = error;
    }
    expect(failure, isA<StateError>());
    final message = failure.toString();
    expect(message, contains('root=historical_root'));
    expect(message, contains('relative=unknown/runtime.marker'));
    expect(message, contains('name=runtime.marker'));
    expect(message, contains('ext=.marker'));
    expect(message, contains('size=8'));
    expect(message, contains('checks='));
    expect(message, isNot(contains(root.path)));
    expect(unknown.existsSync(), isTrue);
    expect(source('sqlite/peerlink_chat.sqlite').existsSync(), isTrue);
    expect(
      source('secure_storage/peerlink.settings.json').existsSync(),
      isTrue,
    );
    await unknown.delete();
    await storage.dispose();
    storage = create();
    await storage.init();
    expect(backup.existsSync(), isFalse);
  });

  test(
    'unknown active source blocks completion without deleting unique bytes',
    () async {
      final unknown = source('legacy-runtime.marker')
        ..writeAsStringSync('old-build-artifact');
      await expectLater(storage.init(), throwsStateError);
      expect(unknown.readAsStringSync(), 'old-build-artifact');
      expect(migration().phase, isNot('complete'));
      final db = database();
      final row = db
          .select(
            "SELECT kind, evidence, cleaned FROM canonical_storage_sources "
            "WHERE source LIKE '%legacy-runtime.marker'",
          )
          .single;
      expect(row['kind'], 'obsolete_evidence');
      expect(row['evidence'], utf8.encode('old-build-artifact'));
      expect(row['cleaned'], 0);
      db.close();
    },
  );

  test(
    'unknown historical state blocks completion and preserves original',
    () async {
      final backup = Directory('${root.path}.pre-migration-v1');
      final legacy = File(
        '${backup.path}/secure_storage/peerlink.notification_mute.v1.json',
      );
      legacy.parent.createSync(recursive: true);
      legacy.writeAsStringSync('{"peer":true}');

      await expectLater(storage.init(), throwsStateError);

      expect(legacy.readAsStringSync(), '{"peer":true}');
      expect(migration().phase, isNot('complete'));
      final db = database();
      final row = db
          .select(
            "SELECT kind, evidence, cleaned FROM canonical_storage_sources "
            "WHERE source LIKE '%peerlink.notification_mute.v1.json'",
          )
          .single;
      expect(row['kind'], 'state_evidence');
      expect(row['evidence'], utf8.encode('{"peer":true}'));
      expect(row['cleaned'], 0);
      db.close();
    },
  );

  test(
    'unique historical state and orphan media require domain recovery',
    () async {
      final backup = Directory('${root.path}.pre-migration-v1');
      final state = File(
        '${backup.path}/secure_storage/peerlink.contacts.json',
      );
      state.parent.createSync(recursive: true);
      state.writeAsStringSync('{"old-contact":{}}');
      final orphan = File('${backup.path}/media/old-peer/orphan.jpg');
      orphan.parent.createSync(recursive: true);
      orphan.writeAsBytesSync([8, 9]);
      await expectLater(storage.init(), throwsStateError);
      expect(state.readAsStringSync(), '{"old-contact":{}}');
      expect(orphan.readAsBytesSync(), [8, 9]);
      expect(migration().phase, isNot('complete'));
      final db = database();
      expect(
        db
            .select(
              "SELECT evidence FROM canonical_storage_sources WHERE kind='state_evidence'",
            )
            .single['evidence'],
        utf8.encode('{"old-contact":{}}'),
      );
      db.close();
    },
  );

  for (final reason in [
    'digest_mismatch',
    'missing_file',
    'not_regular_file',
  ]) {
    test('changed source before promotion reports $reason safely', () async {
      final original = source('secure_storage/peerlink.settings.json');
      final external = File('${root.path}-external-sensitive-fixture');
      addTearDown(() async {
        if (await external.exists()) await external.delete();
      });
      external.writeAsStringSync('{"private-content":"secret"}');
      storage = create(
        observer: (phase) {
          if (phase != 'validation') return;
          if (reason == 'digest_mismatch') {
            original.writeAsStringSync('{"private-content":"secret"}');
          } else {
            original.deleteSync();
            if (reason == 'not_regular_file') {
              Link(original.path).createSync(external.path);
            }
          }
        },
      );
      await expectLater(
        storage.init(),
        throwsA(
          isA<StateError>().having(
            (error) => error.toString(),
            'safe source diagnostic',
            allOf(
              contains('Legacy source changed before promotion'),
              contains('root=active_root rootIndex=0 kind=active_state'),
              contains('namespace=secure_storage'),
              contains('artifact=peerlink.settings.json reason=$reason'),
              isNot(contains(root.path)),
              isNot(contains('private-content')),
              isNot(contains('external-sensitive-fixture')),
            ),
          ),
        ),
      );
      expect(migration().phase, 'staging');
      expect(source('sqlite/peerlink_chat.sqlite').existsSync(), isTrue);
      expect(
        source(
          'secure_storage/peerlink.identity.private_key.json',
        ).existsSync(),
        isTrue,
      );
      expect(external.readAsStringSync(), '{"private-content":"secret"}');
    });
  }

  test(
    'absent historical obsolete lock uses verified encrypted evidence',
    () async {
      final historic = File(
        '${root.path}.pre-migration-v1/secure_storage/peerlink.group_keys.lock',
      );
      historic.parent.createSync(recursive: true);
      historic.writeAsStringSync('');
      storage = create(
        observer: (phase) {
          if (phase == 'validation') historic.deleteSync();
        },
      );
      await storage.init();
      expect(migration().phase, 'complete');
      final db = database();
      final row = db.select(
        'SELECT evidence, cleaned FROM canonical_storage_sources WHERE source=?',
        [historic.path],
      ).single;
      expect(row['evidence'], isNull);
      expect(row['cleaned'], 1);
      db.close();
    },
  );

  test('absent historical application state still blocks promotion', () async {
    final historic = File(
      '${root.path}.pre-migration-v1/secure_storage/peerlink.contacts.json',
    );
    historic.parent.createSync(recursive: true);
    historic.writeAsStringSync('{"historic":{}}');
    storage = create(
      observer: (phase) {
        if (phase == 'validation') historic.deleteSync();
      },
    );
    await expectLater(
      storage.init(),
      throwsA(
        isA<StateError>().having(
          (error) => error.toString(),
          'missing state',
          contains('Historical state has unmigrated records'),
        ),
      ),
    );
    expect(migration().phase, 'staging');
  });

  test(
    'changed source after publication blocks deletion and completion',
    () async {
      storage = create(
        observer: (phase) {
          if (phase == 'canonical_promoted') throw StateError('death');
        },
      );
      await expectLater(storage.init(), throwsStateError);
      source(
        'secure_storage/peerlink.settings.json',
      ).writeAsStringSync('{"theme":"changed"}');
      await storage.dispose();
      storage = create();
      await expectLater(storage.init(), throwsStateError);
      expect(
        source('secure_storage/peerlink.settings.json').existsSync(),
        isTrue,
      );
      expect(migration().phase, isNot('complete'));
    },
  );
  test(
    'group-key promotion is idempotent across pre-publication failure',
    () async {
      source('secure_storage/peerlink.group_keys.json').writeAsStringSync(
        jsonEncode({
          'peerlink.group_key.v2.existing': base64Encode(List.filled(32, 1)),
          'peerlink.group_key_version.v2.existing': 1,
        }),
      );
      source('secure_storage/peerlink.settings.json').writeAsStringSync(
        jsonEncode({
          'theme': 'dark',
          'peerlink.group_key.v2.other': base64Encode(List.filled(32, 2)),
          'peerlink.group_key_version.v2.other': 1,
        }),
      );
      storage = create(
        observer: (phase) {
          if (phase == 'validation') throw StateError('death');
        },
      );
      await expectLater(storage.init(), throwsStateError);
      expect(
        jsonDecode(
          secrets.values['peerlink.group_keys']!,
        )['peerlink.group_key.v2.existing'],
        base64Encode(List.filled(32, 1)),
      );
      await storage.dispose();
      storage = create();
      await storage.init();
      expect(secrets.values['peerlink.group_keys'], isNull);
      expect(
        storage.getGroupKeys().get('peerlink.group_key.v2.existing'),
        base64Encode(List.filled(32, 1)),
      );
      expect(
        storage.getGroupKeys().get('peerlink.group_key.v2.other'),
        base64Encode(List.filled(32, 2)),
      );
    },
  );

  for (final phase in ['staging', 'canonical_promoted', 'legacy_cleanup']) {
    test('iOS container relocation resumes $phase cleanup', () async {
      final container = await Directory.systemTemp.createTemp(
        'canonical-container-',
      );
      final newPath = '${container.path}-relocated';
      const relative = 'Library/Application Support/peerlink';
      Directory(
        '${container.path}/Library/Application Support',
      ).createSync(recursive: true);
      root = await root.rename('${container.path}/$relative');
      storage = create(
        observer: (value) {
          if (value == phase) throw StateError('death');
        },
      );
      try {
        await expectLater(storage.init(), throwsStateError);
        await storage.dispose();
        final moved = await container.rename(newPath);
        root = Directory('${moved.path}/$relative');
        storage = create();
        await storage.init();
        expect(migration().phase, 'complete');
        expect(
          source('secure_storage/peerlink.settings.json').existsSync(),
          isFalse,
        );
        expect(source('media/peer/old.jpg').existsSync(), isFalse);
        expect(source('sqlite/peerlink_chat.sqlite').existsSync(), isFalse);
      } finally {
        await storage.dispose();
        if (await container.exists()) await container.delete(recursive: true);
        final moved = Directory(newPath);
        if (await moved.exists()) await moved.delete(recursive: true);
        root = await Directory.systemTemp.createTemp('canonical-upgrade-');
      }
    });
  }

  test(
    'iOS source rebase merges duplicate picker aliases idempotently',
    () async {
      await storage.init();
      await storage.dispose();

      final container = await Directory.systemTemp.createTemp(
        'canonical-rebase-',
      );
      const relative = 'Library/Application Support/peerlink';
      Directory(
        '${container.path}/Library/Application Support',
      ).createSync(recursive: true);
      root = await root.rename('${container.path}/$relative');

      final db = database();
      db.execute(
        'CREATE TABLE IF NOT EXISTS media_picker_inventory ('
        'source TEXT PRIMARY KEY, size INTEGER NOT NULL, state TEXT NOT NULL)',
      );
      final current =
          '${container.path}/Documents/picked_images/image_test.jpg';
      final old = '/old-sandbox/Documents/picked_images/image_test.jpg';
      db.execute(
        'INSERT OR REPLACE INTO media_picker_inventory VALUES (?, 3, ?)',
        [current, 'promoted'],
      );
      db.execute(
        'INSERT OR REPLACE INTO media_picker_inventory VALUES (?, 3, ?)',
        [old, 'cleaned'],
      );
      for (final path in [
        '${container.path}/tmp/.peerlink/logs/app.log',
        '/old-sandbox/tmp/.peerlink/logs/app.log',
      ]) {
        db.execute(
          'INSERT INTO canonical_storage_sources VALUES (?, ?, ?, ?, 0)',
          [path, 'obsolete_evidence', path, utf8.encode(path)],
        );
      }
      db.close();

      final migration = CanonicalStorageMigration(
        root: root,
        key: secrets.values[CanonicalDatabase.keyName]!,
        secrets: secrets,
        historicalRoots: StorageServicePaths.historicalStorageRoots(root),
      );
      migration.rebaseSources();
      migration.requireComplete();
      await migration.inventory();

      final check = database();
      final logs = check.select(
        "SELECT source, evidence, cleaned FROM canonical_storage_sources WHERE source LIKE '%/logs/app.log'",
      );
      expect(logs.length, 2);
      for (final log in logs) {
        expect(log['evidence'], utf8.encode(log['source'] as String));
        expect(log['cleaned'], 1);
      }
      final rows = check.select(
        'SELECT source, size, state FROM media_picker_inventory '
        'WHERE source LIKE ?',
        ['%/Documents/picked_images/image_test.jpg'],
      );
      expect(rows.length, 1);
      expect(rows.single['source'], current);
      expect(rows.single['size'], 3);
      expect(rows.single['state'], 'inventoried');
      check.close();

      await container.delete(recursive: true);
      root = await Directory.systemTemp.createTemp('canonical-upgrade-');
      storage = create();
    },
  );

  test('platform mutable source remains until global publication', () async {
    secrets.values['peerlink.contacts'] = '{"legacy-contact":{}}';
    storage = create(
      observer: (phase) {
        if (phase == 'canonical_promoted') throw StateError('death');
      },
    );
    await expectLater(storage.init(), throwsStateError);
    expect(secrets.values['peerlink.contacts'], isNotNull);
    await storage.dispose();
    storage = create();
    await storage.init();
    expect(secrets.values['peerlink.contacts'], isNull);
    expect(storage.getContacts().get('legacy-contact'), isA<Map>());
  });
  test('missing media is counted without inventing bytes', () async {
    source('media/peer/old.jpg').deleteSync();
    await storage.init();
    final db = database();
    final counts = db
        .select('SELECT missing, ambiguous FROM canonical_storage_media_counts')
        .single;
    expect(counts['missing'], 1);
    expect(counts['ambiguous'], 0);
    expect(db.select('SELECT count(*) AS n FROM chat_messages').single['n'], 1);
    db.close();
  });

  test(
    'conflicting historical media blocks promotion and preserves both sources',
    () async {
      final conflict = File('${root.path}.pre-migration-v1/media/peer/old.jpg');
      conflict.parent.createSync(recursive: true);
      conflict.writeAsBytesSync([9, 9, 9]);
      await expectLater(storage.init(), throwsStateError);
      expect(source('media/peer/old.jpg').readAsBytesSync(), [1, 2, 3]);
      expect(conflict.readAsBytesSync(), [9, 9, 9]);
      expect(migration().phase, 'staging');
    },
  );

  test('historical account metadata keeps platform-first secret', () async {
    const keyName = 'peerlink.account.identity.v1';
    secrets.values[keyName] = 'current-platform-metadata';
    final stale = File(
      '${root.path}.pre-migration-v1/secure_storage/$keyName.json',
    );
    stale.parent.createSync(recursive: true);
    stale.writeAsStringSync('outdated-historical-metadata');
    await storage.init();
    expect(secrets.values[keyName], 'current-platform-metadata');
    expect(stale.existsSync(), isFalse);
    expect(migration().phase, 'complete');
  });

  test(
    'missing historical group keys merge without overwriting current',
    () async {
      source('secure_storage/peerlink.group_keys.json').writeAsStringSync(
        jsonEncode({
          'peerlink.group_key.v2.shared': base64Encode(List.filled(32, 1)),
          'peerlink.group_key_version.v2.shared': 1,
          'peerlink.group_key.v2.current': base64Encode(List.filled(32, 2)),
          'peerlink.group_key_version.v2.current': 1,
        }),
      );
      final historic = File(
        '${root.path}.pre-migration-v1/secure_storage/peerlink.group_keys.json',
      );
      historic.parent.createSync(recursive: true);
      historic.writeAsStringSync(
        jsonEncode({
          'peerlink.group_key.v2.shared': base64Encode(List.filled(32, 1)),
          'peerlink.group_key_version.v2.shared': 1,
          'peerlink.group_key.v2.historical': base64Encode(List.filled(32, 3)),
          'peerlink.group_key_version.v2.historical': 1,
        }),
      );
      await storage.init();
      final group = storage.getGroupKeys();
      expect(
        group.get('peerlink.group_key.v2.shared'),
        base64Encode(List.filled(32, 1)),
      );
      expect(
        group.get('peerlink.group_key.v2.current'),
        base64Encode(List.filled(32, 2)),
      );
      expect(
        group.get('peerlink.group_key.v2.historical'),
        base64Encode(List.filled(32, 3)),
      );
      expect(secrets.values['peerlink.group_keys'], isNull);
      expect(historic.existsSync(), isFalse);
    },
  );

  test('different historical group key values block cleanup', () async {
    source(
      'secure_storage/peerlink.group_keys.json',
    ).writeAsStringSync('{"same-key":"active"}');
    final historic = File(
      '${root.path}.pre-migration-v1/secure_storage/peerlink.group_keys.json',
    );
    historic.parent.createSync(recursive: true);
    historic.writeAsStringSync('{"same-key":"other"}');
    await expectLater(
      storage.init(),
      throwsA(
        isA<StateError>().having(
          (error) => error.toString(),
          'group conflict',
          allOf(
            contains('conflicting=1'),
            contains('missing=0'),
            contains('types=version:0,group:0,other:1'),
          ),
        ),
      ),
    );
    expect(historic.existsSync(), isTrue);
    expect(migration().phase, isNot('complete'));
  });

  test('paired group key/version conflict remains blocked', () async {
    const id = 'opaque-test';
    const key = 'peerlink.group_key.v2.$id';
    const version = 'peerlink.group_key_version.v2.$id';
    source(
      'secure_storage/peerlink.group_keys.json',
    ).writeAsStringSync(jsonEncode({key: 'current', version: 4}));
    final backup = File(
      '${root.path}.pre-migration-v1/secure_storage/peerlink.group_keys.json',
    );
    backup.parent.createSync(recursive: true);
    backup.writeAsStringSync(jsonEncode({key: 'historic', version: 3}));
    await expectLater(
      storage.init(),
      throwsA(
        isA<StateError>().having(
          (error) => error.toString(),
          'pair classification',
          allOf(
            contains('pairs=1 unpaired=0'),
            contains('historicalVersions=older:1,newer:0,invalid:0'),
            isNot(contains(id)),
          ),
        ),
      ),
    );
    expect(backup.existsSync(), isTrue);
  });

  test(
    'older group rotation is promoted from quarantine to canonical history',
    () async {
      const group = 'fixture';
      final oldKey = base64Encode(List<int>.filled(32, 4));
      final newKey = base64Encode(List<int>.filled(32, 8));
      final k = 'peerlink.group_key.v2.$group';
      final v = 'peerlink.group_key_version.v2.$group';
      source(
        'secure_storage/peerlink.group_keys.json',
      ).writeAsStringSync(jsonEncode({k: newKey, v: 4}));
      final backup = File(
        '${root.path}.pre-migration-v1/secure_storage/peerlink.group_keys.json',
      );
      backup.parent.createSync(recursive: true);
      backup.writeAsStringSync(jsonEncode({k: oldKey, v: 3}));
      await storage.init();
      expect(storage.getGroupKeys().get(k), newKey);
      expect(storage.getGroupKeys().get(v), 4);
      final keys = GroupKeyService.forSecretStateBox(storage.getGroupKeys());
      expect(await keys.loadKey(group, 3), oldKey);
      expect(secrets.values['peerlink.group_keys'], isNull);
      expect(secrets.values['peerlink.group_keys.recovery.v1'], isNull);
      expect(backup.existsSync(), isFalse);
    },
  );

  test('historical secret conflict is retained and blocks completion', () async {
    final conflict = File(
      '${root.path}.pre-migration-v1/secure_storage/peerlink.identity.private_key.json',
    );
    conflict.parent.createSync(recursive: true);
    conflict.writeAsStringSync('other-key');
    await expectLater(
      storage.init(),
      throwsA(
        isA<StateError>().having(
          (error) => error.toString(),
          'diagnostic',
          allOf(
            contains('key=peerlink.identity.private_key'),
            contains('root=historical_root'),
          ),
        ),
      ),
    );
    expect(conflict.existsSync(), isTrue);
    expect(
      source('secure_storage/peerlink.identity.private_key.json').existsSync(),
      isTrue,
    );
    expect(migration().phase, 'staging');
  });

  test(
    'changing and oversized diagnostics do not gate migration or headless',
    () async {
      final log = File('${root.path}.pre-migration-v1/logs/app.log');
      log.parent.createSync(recursive: true);
      final handle = log.openSync(mode: FileMode.write);
      handle.truncateSync(16 * 1024 * 1024 + 1);
      handle.closeSync();
      storage = create(
        observer: (phase) {
          if (phase == 'validation') {
            log.writeAsStringSync('replacement diagnostic');
          }
        },
      );
      await storage.init();
      expect(migration().phase, 'complete');
      expect(storage.getSettings().get('theme'), 'dark');
      expect(log.readAsStringSync(), 'replacement diagnostic');
      final db = database();
      expect(
        db.select('SELECT 1 FROM canonical_storage_sources WHERE source=?', [
          log.path,
        ]),
        isEmpty,
      );
      db.execute(
        'INSERT INTO canonical_storage_sources VALUES (?, ?, ?, ?, 0)',
        [
          log.path,
          'obsolete_evidence',
          'old-digest',
          utf8.encode('old diagnostics'),
        ],
      );
      db.close();
      await storage.dispose();
      storage = create();
      await storage.initLightweight();
      expect(storage.getSettings().get('theme'), 'dark');
      await storage.dispose();
      storage = create();
      await storage.init();
      final reopened = database();
      final row = reopened.select(
        'SELECT evidence, cleaned FROM canonical_storage_sources WHERE source=?',
        [log.path],
      ).single;
      expect(row['evidence'], utf8.encode('old diagnostics'));
      // Complete opens retain ignored diagnostics without rewriting the journal.
      expect(row['cleaned'], 0);
      reopened.close();
    },
  );

  test(
    'interrupted migration ignores old log digest but still validates state',
    () async {
      storage = create(
        observer: (phase) {
          if (phase == 'validation') throw StateError('interrupted');
        },
      );
      await expectLater(storage.init(), throwsStateError);
      await storage.dispose();
      final log = File('${root.path}.pre-migration-v1/logs/app.log');
      log.parent.createSync(recursive: true);
      log.writeAsStringSync('new diagnostics');
      final db = database();
      db.execute(
        'INSERT INTO canonical_storage_sources VALUES (?, ?, ?, ?, 0)',
        [
          log.path,
          'obsolete_evidence',
          'old-digest',
          utf8.encode('old diagnostics'),
        ],
      );
      db.close();
      storage = create();
      await storage.init();
      expect(migration().phase, 'complete');
      expect(storage.getSettings().get('theme'), 'dark');
      expect(log.existsSync(), isTrue);
    },
  );

  test('diagnostic exclusion does not bypass pending domain cleanup', () async {
    await storage.init();
    final db = database();
    db.execute('INSERT INTO canonical_storage_sources VALUES (?, ?, ?, ?, 0)', [
      '${root.path}.pre-migration-v1/secure_storage/peerlink.settings.json',
      'state_evidence',
      'fixture',
      utf8.encode('fixture'),
    ]);
    db.close();
    expect(() => migration().requireComplete(), throwsStateError);
  });

  test('symlinked historical inputs never reach destructive cleanup', () async {
    final backup = Directory('${root.path}.pre-migration-v1')..createSync();
    final target = source('secure_storage/peerlink.settings.json');
    Link('${backup.path}/source-link').createSync(target.path);
    await expectLater(storage.init(), throwsStateError);
    expect(target.existsSync(), isTrue);
  });
  test(
    'parent replaced by symlink before unlink cannot consume external media',
    () async {
      storage = create(
        observer: (phase) {
          if (phase == 'references_migrated') throw StateError('death');
        },
      );
      await expectLater(storage.init(), throwsStateError);
      await storage.dispose();
      final peer = Directory('${root.path}/media/peer');
      final external = await peer.rename('${root.path}/external-recovery');
      Link(peer.path).createSync(external.path);
      storage = create();
      await expectLater(storage.init(), throwsStateError);
      expect(File('${external.path}/old.jpg').readAsBytesSync(), [1, 2, 3]);
      expect(migration().phase, isNot('complete'));
    },
  );
}
