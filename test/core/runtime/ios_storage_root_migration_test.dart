import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/ios_media_reconciliation.dart';
import 'package:peerlink/core/runtime/ios_storage_root_migration.dart';
import 'package:peerlink/core/runtime/storage_service_paths.dart';
import 'package:peerlink/core/runtime/storage_service.dart';

void main() {
  late Directory container;
  late Directory canonical;
  late Directory legacy;
  setUp(() async {
    container = await Directory.systemTemp.createTemp('ios_media_root_');
    canonical = Directory(
      '${container.path}/Library/Application Support/peerlink',
    );
    legacy = Directory('${container.path}/tmp/.peerlink');
  });
  tearDown(() async {
    await StorageService.resetForTesting();
    await container.delete(recursive: true);
  });

  Database seed(Directory root, String value) {
    final sqlite = Directory('${root.path}/sqlite')
      ..createSync(recursive: true);
    final db = sqlite3.open('${sqlite.path}/peerlink_chat.sqlite');
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('CREATE TABLE evidence(value TEXT)');
    db.execute('INSERT INTO evidence VALUES (?)', [value]);
    return db;
  }

  Future<Directory> migrate() => IosStorageRootMigration.resolve(
    destination: canonical,
    legacyRoots: [legacy],
  );

  test(
    'v2 marker recovers newer rollback WAL messages without replacing current history',
    () async {
      Future<void> seedChat(Directory root) async {
        final storage = StorageService();
        await storage.initForTesting(rootDirectory: root);
        final db = sqlite3.open('${root.path}/sqlite/peerlink_chat.sqlite');
        db.execute('INSERT INTO chat_summaries(peer_id,name) VALUES (?,?)', [
          'peer',
          'Current name',
        ]);
        db.execute(
          'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
          [
            'shared',
            'peer',
            100,
            jsonEncode({
              'id': 'shared',
              'peerId': 'peer',
              'incoming': true,
              'isRead': true,
              'text': 'current',
            }),
          ],
        );
        db.close();
        await StorageService.resetForTesting();
      }

      await seedChat(canonical);
      await seedChat(legacy);
      final marker = File(
        '${canonical.path}/${IosStorageRootMigration.marker}',
      );
      await marker.writeAsString('1');
      await marker.setLastModified(DateTime(2020));
      final current = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      current.execute(
        'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
        [
          'canonical-only',
          'peer',
          120,
          jsonEncode({
            'id': 'canonical-only',
            'peerId': 'peer',
            'incoming': false,
            'text': 'canonical',
          }),
        ],
      );
      current.execute('INSERT INTO chat_summaries(peer_id,name) VALUES (?,?)', [
        'cleared-chat',
        'Cleared',
      ]);
      current.close();
      final old = sqlite3.open('${legacy.path}/sqlite/peerlink_chat.sqlite');
      old.execute('PRAGMA journal_mode=WAL');
      // Deliberately out-of-order timestamps exercise frozen cutoffs.
      for (final (id, ts) in [
        ('newer-2', 300),
        ('newer-1', 200),
        ('old-deleted', 50),
      ]) {
        old.execute(
          'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
          [
            id,
            'peer',
            ts,
            jsonEncode({
              'id': id,
              'peerId': 'peer',
              'timestamp': DateTime.fromMillisecondsSinceEpoch(
                ts,
              ).toIso8601String(),
              'incoming': true,
              'isRead': false,
            }),
          ],
        );
      }
      old.execute('INSERT INTO chat_summaries(peer_id,name) VALUES (?,?)', [
        'deleted-chat',
        'Deleted',
      ]);
      old.execute(
        'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
        [
          'deleted-chat-message',
          'deleted-chat',
          400,
          jsonEncode({
            'id': 'deleted-chat-message',
            'incoming': true,
            'isRead': false,
          }),
        ],
      );
      old.execute('INSERT INTO chat_summaries(peer_id,name) VALUES (?,?)', [
        'cleared-chat',
        'Cleared',
      ]);
      old.execute(
        'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
        [
          'cleared-message',
          'cleared-chat',
          400,
          jsonEncode({
            'id': 'cleared-message',
            'incoming': true,
            'isRead': false,
          }),
        ],
      );
      try {
        final sourceDb = File('${legacy.path}/sqlite/peerlink_chat.sqlite');
        final sourceWal = File('${sourceDb.path}-wal');
        final beforeDb = sourceDb.readAsBytesSync();
        final beforeWal = sourceWal.readAsBytesSync();
        final failing = sqlite3.open(
          '${canonical.path}/sqlite/peerlink_chat.sqlite',
        );
        failing.execute(
          "CREATE TRIGGER fail_recovery BEFORE INSERT ON chat_messages WHEN NEW.message_id LIKE 'newer%' BEGIN SELECT RAISE(ABORT, 'injected'); END",
        );
        failing.close();
        await expectLater(migrate(), throwsA(isA<SqliteException>()));
        expect(
          File(
            '${canonical.path}/${IosStorageRootMigration.historyMarker}',
          ).existsSync(),
          isFalse,
        );
        final retry = sqlite3.open(
          '${canonical.path}/sqlite/peerlink_chat.sqlite',
        );
        expect(
          retry.select('SELECT COUNT(*) AS n FROM chat_messages').single['n'],
          2,
        );
        retry.execute('DROP TRIGGER fail_recovery');
        retry.close();
        await migrate();
        await migrate();
        expect(sourceDb.readAsBytesSync(), beforeDb);
        expect(sourceWal.readAsBytesSync(), beforeWal);
        final restored = sqlite3.open(
          '${canonical.path}/sqlite/peerlink_chat.sqlite',
        );
        try {
          expect(
            restored
                .select(
                  'SELECT message_id FROM chat_messages ORDER BY message_id',
                )
                .map((r) => r['message_id']),
            ['canonical-only', 'newer-1', 'newer-2', 'shared'],
          );
          final summary = restored
              .select(
                "SELECT name,unread_count,last_message_json FROM chat_summaries WHERE peer_id = 'peer'",
              )
              .single;
          expect(summary['name'], 'Current name');
          expect(summary['unread_count'], 2);
          expect(
            (jsonDecode(summary['last_message_json'] as String) as Map)['id'],
            'newer-2',
          );
        } finally {
          restored.close();
        }
        expect(
          old.select('SELECT COUNT(*) AS n FROM chat_messages').single['n'],
          6,
        );
        // A subsequent old-build write changes the source fingerprint and is
        // recovered once, even though both root and recovery markers already exist.
        old.execute(
          'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
          [
            'later',
            'peer',
            500,
            jsonEncode({'id': 'later', 'incoming': true, 'isRead': true}),
          ],
        );
        await migrate();
        final again = sqlite3.open(
          '${canonical.path}/sqlite/peerlink_chat.sqlite',
        );
        try {
          expect(
            again.select('SELECT COUNT(*) AS n FROM chat_messages').single['n'],
            5,
          );
        } finally {
          again.close();
        }
      } finally {
        old.close();
      }
    },
  );

  test(
    'migrates committed WAL, settings and media to durable root without removing source',
    () async {
      final db = seed(legacy, 'legacy');
      try {
        final media = File('${legacy.path}/media/peer/1-photo.jpg');
        await media.parent.create(recursive: true);
        await media.writeAsBytes([1, 2, 3]);
        final settings = File('${legacy.path}/secure_storage/box.json');
        await settings.parent.create(recursive: true);
        await settings.writeAsString('{"settings":true}');
        await File('${legacy.path}/secure_storage/test.lock').writeAsString('');
        expect((await migrate()).path, canonical.path);
        final copied = sqlite3.open(
          '${canonical.path}/sqlite/peerlink_chat.sqlite',
        );
        try {
          expect(
            copied.select('SELECT value FROM evidence').single['value'],
            'legacy',
          );
        } finally {
          copied.close();
        }
        expect(
          await File('${canonical.path}/media/peer/1-photo.jpg').readAsBytes(),
          [1, 2, 3],
        );
        expect(
          await File(
            '${canonical.path}/secure_storage/box.json',
          ).readAsString(),
          '{"settings":true}',
        );
        expect(
          await File('${canonical.path}/secure_storage/test.lock').exists(),
          isFalse,
        );
        expect(await media.exists(), isTrue);
        expect(
          await File(
            '${canonical.path}/${IosStorageRootMigration.marker}',
          ).exists(),
          isTrue,
        );
      } finally {
        db.close();
      }
    },
  );

  test(
    'newer active tmp root takes precedence, preserving previous durable root as backup',
    () async {
      final old = seed(canonical, 'old');
      old.close();
      File(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      ).setLastModifiedSync(DateTime(2020));
      final newer = seed(legacy, 'active');
      newer.close();
      await migrate();
      final current = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      final backup = sqlite3.open(
        '${canonical.path}.pre-migration-v2/sqlite/peerlink_chat.sqlite',
      );
      try {
        expect(
          current.select('SELECT value FROM evidence').single['value'],
          'active',
        );
        expect(
          backup.select('SELECT value FROM evidence').single['value'],
          'old',
        );
      } finally {
        current.close();
        backup.close();
      }
    },
  );

  test(
    'restart marker prevents stale legacy reimport even when legacy timestamp changes',
    () async {
      final db = seed(legacy, 'original');
      db.close();
      await migrate();
      final stale = sqlite3.open('${legacy.path}/sqlite/peerlink_chat.sqlite');
      stale.execute("UPDATE evidence SET value = 'stale'");
      stale.close();
      await migrate();
      final current = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        expect(
          current.select('SELECT value FROM evidence').single['value'],
          'original',
        );
      } finally {
        current.close();
      }
    },
  );

  test(
    'interrupted promotion resumes from complete stage after old-root rename',
    () async {
      final stage = Directory('${canonical.path}.migration-v2');
      final db = seed(stage, 'staged');
      db.close();
      await File(
        '${stage.path}/${IosStorageRootMigration.marker}',
      ).writeAsString('1');
      await Directory(
        '${canonical.path}.pre-migration-v2',
      ).create(recursive: true);
      await migrate();
      expect(await stage.exists(), isFalse);
      final current = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        expect(
          current.select('SELECT value FROM evidence').single['value'],
          'staged',
        );
      } finally {
        current.close();
      }
    },
  );

  test(
    'failed snapshot leaves both roots intact and does not mark migration complete',
    () async {
      final db = seed(canonical, 'keep');
      db.close();
      File(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      ).setLastModifiedSync(DateTime(2020));
      final corrupt = File('${legacy.path}/sqlite/peerlink_chat.sqlite');
      await corrupt.parent.create(recursive: true);
      await corrupt.writeAsString('not a SQLite database');
      await expectLater(migrate(), throwsA(isA<SqliteException>()));
      expect(
        await File(
          '${canonical.path}/${IosStorageRootMigration.marker}',
        ).exists(),
        isFalse,
      );
      expect(await corrupt.readAsString(), 'not a SQLite database');
      final current = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        expect(
          current.select('SELECT value FROM evidence').single['value'],
          'keep',
        );
      } finally {
        current.close();
      }
    },
  );

  test(
    'local recovery searches rebased legacy tmp without HOME/TMPDIR or old path',
    () async {
      final file = File('${legacy.path}/media/peer/1-renamed.jpg');
      await file.parent.create(recursive: true);
      await file.writeAsBytes([1]);
      final storage = StorageService();
      await storage.initForTesting(rootDirectory: canonical);
      final recovered = await storage.recoverMediaFromLegacy(
        peerId: 'peer',
        messageId: '1',
        fileName: 'photo.jpg',
      );
      expect(recovered, '${canonical.path}/media/peer/1-photo.jpg');
      expect(await file.exists(), isTrue);
      expect(
        StorageServicePaths.iosContainerForMediaRoot('${canonical.path}/media'),
        container.path,
      );
    },
  );

  test(
    'native support-root candidates explicitly include tmp independent of caches provider',
    () {
      final candidates = StorageServicePaths.iosLegacyStorageRoots(
        canonical.parent,
      ).map((directory) => directory.path).toList();
      expect(candidates, contains('${container.path}/tmp/.peerlink'));
      expect(
        candidates,
        contains('${container.path}/Library/Caches/.peerlink'),
      );
    },
  );

  test(
    'v1 wrong-root marker restores old history and keeps newly received messages',
    () async {
      Future<void> seedHistory(Directory root, String id) async {
        final storage = StorageService();
        await storage.initForTesting(rootDirectory: root);
        final db = sqlite3.open('${root.path}/sqlite/peerlink_chat.sqlite');
        try {
          db.execute(
            "INSERT INTO chat_summaries(peer_id, name) VALUES ('peer', 'peer')",
          );
          db.execute(
            'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
            [
              id,
              'peer',
              1,
              '{"id":"$id","peerId":"peer","incoming":true,"isRead":false}',
            ],
          );
        } finally {
          db.close();
        }
        await StorageService.resetForTesting();
      }

      await seedHistory(legacy, 'old-1');
      final old = sqlite3.open('${legacy.path}/sqlite/peerlink_chat.sqlite');
      old.execute(
        'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
        [
          'old-2',
          'peer',
          2,
          '{"id":"old-2","peerId":"peer","incoming":true,"isRead":false}',
        ],
      );
      old.close();
      await seedHistory(canonical, 'new-1');
      await File('${canonical.path}/.ios-durable-root-v1').writeAsString('1');
      await File(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      ).setLastModified(DateTime(2030));
      await migrate();
      final restored = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        expect(
          restored
              .select(
                'SELECT message_id FROM chat_messages ORDER BY message_id',
              )
              .map((row) => row['message_id']),
          ['new-1', 'old-1', 'old-2'],
        );
        expect(
          restored
              .select('SELECT unread_count FROM chat_summaries')
              .single['unread_count'],
          3,
        );
      } finally {
        restored.close();
      }
      expect(
        await File(
          '${canonical.path}.pre-migration-v2/sqlite/peerlink_chat.sqlite',
        ).exists(),
        isTrue,
      );
      await migrate();
    },
  );

  test(
    'picked original recovery is opt-in, validates UUID name and exact size',
    () async {
      const name = 'image_12345678-1234-1234-1234-123456789abc_1790000000.heic';
      final picked = File('${container.path}/Documents/picked_images/$name');
      await picked.parent.create(recursive: true);
      await picked.writeAsBytes([1, 2, 3]);
      final storage = StorageService();
      await storage.initForTesting(rootDirectory: canonical);
      expect(
        await storage.recoverMediaFromLegacy(
          peerId: 'peer',
          messageId: '1',
          fileName: name,
          expectedSizeBytes: 3,
        ),
        isNull,
      );
      expect(
        await storage.recoverMediaFromLegacy(
          peerId: 'peer',
          messageId: '1',
          fileName: name,
          allowPickedImageRecovery: true,
          expectedSizeBytes: 4,
        ),
        isNull,
      );
      final recovered = await storage.recoverMediaFromLegacy(
        peerId: 'peer',
        messageId: '1',
        fileName: name,
        allowPickedImageRecovery: true,
        expectedSizeBytes: 3,
      );
      expect(recovered, '${canonical.path}/media/peer/1-$name');
      expect(await picked.exists(), isTrue);
      final generic = File('${picked.parent.path}/photo.jpg');
      await generic.writeAsBytes([1, 2, 3]);
      expect(
        await storage.recoverMediaFromLegacy(
          peerId: 'peer',
          messageId: '2',
          fileName: 'photo.jpg',
          allowPickedImageRecovery: true,
          expectedSizeBytes: 3,
        ),
        isNull,
      );
    },
  );

  test(
    'media reconciliation runs after durable-root marker and unions tmp caches and backups',
    () async {
      final caches = Directory('${container.path}/Library/Caches/.peerlink');
      final backup = Directory('${canonical.path}.pre-migration-v2');
      final sqlite = Directory('${canonical.path}/sqlite')
        ..createSync(recursive: true);
      final db = sqlite3.open('${sqlite.path}/peerlink_chat.sqlite');
      db.execute('''
        CREATE TABLE chat_messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
          message_id TEXT NOT NULL,
          peer_id TEXT NOT NULL,
          timestamp_ms INTEGER NOT NULL,
          payload_json TEXT NOT NULL,
          UNIQUE(peer_id, message_id)
        )
      ''');
      db.execute('''
        CREATE TABLE chat_summaries (
          peer_id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          unread_count INTEGER NOT NULL DEFAULT 0,
          messages_loaded INTEGER NOT NULL DEFAULT 0,
          has_more_messages INTEGER NOT NULL DEFAULT 1,
          last_message_json TEXT,
          updated_at_ms INTEGER
        )
      ''');
      Map<String, dynamic> payload(String id, String peer, String oldPath) => {
        'id': id,
        'peerId': peer,
        'text': 'photo.jpg',
        'fileName': 'photo.jpg',
        'fileSizeBytes': 3,
        'kind': 'file',
        'incoming': true,
        'timestamp': '2026-01-01T00:00:00.000Z',
        'localFilePath': oldPath,
        'transferId': 'dirblob:$id',
        'transferStatus': 'Повторная загрузка',
      };
      final rows = [
        payload('m1', 'peer-a', '${legacy.path}/media/peer-a/m1-photo.jpg'),
        payload('m2', 'peer-b', '${caches.path}/media/peer-b/m2-photo.jpg'),
        payload('m3', 'peer-c', '${backup.path}/media/peer-c/m3-photo.jpg'),
      ];
      for (final row in rows) {
        db.execute(
          'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
          [row['id'], row['peerId'], 1, jsonEncode(row)],
        );
        db.execute(
          'INSERT INTO chat_summaries(peer_id, name, last_message_json) VALUES (?, ?, ?)',
          [row['peerId'], row['peerId'], jsonEncode(row)],
        );
      }
      db.close();
      await File(
        '${canonical.path}/${IosStorageRootMigration.marker}',
      ).writeAsString('1');

      for (final item in [
        (legacy, 'peer-a', 'm1'),
        (caches, 'peer-b', 'm2'),
        (backup, 'peer-c', 'm3'),
      ]) {
        final file = File(
          '${item.$1.path}/media/${item.$2}/${item.$3}-photo.jpg',
        );
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1, 2, 3]);
      }

      await IosMediaReconciliation.reconcile(
        canonicalRoot: canonical,
        sourceRoots: [legacy, caches, backup],
      );

      final restored = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        final payloads = restored
            .select(
              'SELECT payload_json FROM chat_messages ORDER BY message_id',
            )
            .map(
              (row) =>
                  jsonDecode(row['payload_json'] as String)
                      as Map<String, dynamic>,
            )
            .toList();
        expect(payloads.map((row) => row['localFilePath']), [
          'media:v1:peer-a/m1-photo.jpg',
          'media:v1:peer-b/m2-photo.jpg',
          'media:v1:peer-c/m3-photo.jpg',
        ]);
        expect(payloads.every((row) => row['transferStatus'] == null), isTrue);
        final summaries = restored
            .select(
              'SELECT last_message_json FROM chat_summaries ORDER BY peer_id',
            )
            .map(
              (row) =>
                  jsonDecode(row['last_message_json'] as String)
                      as Map<String, dynamic>,
            )
            .toList();
        expect(summaries.map((row) => row['localFilePath']), [
          'media:v1:peer-a/m1-photo.jpg',
          'media:v1:peer-b/m2-photo.jpg',
          'media:v1:peer-c/m3-photo.jpg',
        ]);
      } finally {
        restored.close();
      }

      for (final item in [
        (legacy, 'peer-a', 'm1'),
        (caches, 'peer-b', 'm2'),
        (backup, 'peer-c', 'm3'),
      ]) {
        expect(
          await File(
            '${item.$1.path}/media/${item.$2}/${item.$3}-photo.jpg',
          ).exists(),
          isTrue,
        );
        expect(
          await File(
            '${canonical.path}/media/${item.$2}/${item.$3}-photo.jpg',
          ).readAsBytes(),
          [1, 2, 3],
        );
      }

      final marker =
          jsonDecode(
                await File(
                  '${canonical.path}/${IosMediaReconciliation.marker}',
                ).readAsString(),
              )
              as Map<String, dynamic>;
      expect(marker['copiedFiles'], 3);
      expect(marker['repairedMessages'], 3);
      expect(marker['missingMessages'], 0);
    },
  );

  test(
    'media reconciliation never overwrites conflicting canonical bytes',
    () async {
      final source = File('${legacy.path}/media/peer/m1-photo.jpg');
      await source.parent.create(recursive: true);
      await source.writeAsBytes([1, 2, 3]);
      final current = File('${canonical.path}/media/peer/m1-photo.jpg');
      await current.parent.create(recursive: true);
      await current.writeAsBytes([9, 9, 9]);

      await IosMediaReconciliation.reconcile(
        canonicalRoot: canonical,
        sourceRoots: [legacy],
      );

      expect(await current.readAsBytes(), [9, 9, 9]);
      expect(await source.readAsBytes(), [1, 2, 3]);
      final marker =
          jsonDecode(
                await File(
                  '${canonical.path}/${IosMediaReconciliation.marker}',
                ).readAsString(),
              )
              as Map<String, dynamic>;
      expect(marker['conflictingFiles'], 1);
    },
  );

  test(
    'media reconciliation recovers a safe outgoing picked original before UI load',
    () async {
      const fileName =
          'image_12345678-1234-1234-1234-123456789abc_1790000000.heic';
      final sqlite = Directory('${canonical.path}/sqlite')
        ..createSync(recursive: true);
      final db = sqlite3.open('${sqlite.path}/peerlink_chat.sqlite');
      db.execute('''
        CREATE TABLE chat_messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
          message_id TEXT NOT NULL,
          peer_id TEXT NOT NULL,
          timestamp_ms INTEGER NOT NULL,
          payload_json TEXT NOT NULL,
          UNIQUE(peer_id, message_id)
        )
      ''');
      final payload = <String, dynamic>{
        'id': 'm4',
        'peerId': 'peer-d',
        'text': fileName,
        'fileName': fileName,
        'fileSizeBytes': 3,
        'kind': 'file',
        'incoming': false,
        'timestamp': '2026-01-01T00:00:00.000Z',
        'localFilePath': '/old/Documents/picked_images/$fileName',
      };
      db.execute(
        'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
        ['m4', 'peer-d', 1, jsonEncode(payload)],
      );
      db.close();

      final pickedRoot = Directory('${container.path}/Documents/picked_images');
      final picked = File('${pickedRoot.path}/$fileName');
      await picked.parent.create(recursive: true);
      await picked.writeAsBytes([7, 8, 9]);

      await IosMediaReconciliation.reconcile(
        canonicalRoot: canonical,
        sourceRoots: const [],
        pickedImagesRoot: pickedRoot,
      );

      final restored = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        final json =
            jsonDecode(
                  restored
                          .select('SELECT payload_json FROM chat_messages')
                          .single['payload_json']
                      as String,
                )
                as Map<String, dynamic>;
        expect(json['localFilePath'], 'media:v1:peer-d/m4-$fileName');
      } finally {
        restored.close();
      }
      expect(await picked.readAsBytes(), [7, 8, 9]);
      expect(
        await File('${canonical.path}/media/peer-d/m4-$fileName').readAsBytes(),
        [7, 8, 9],
      );
    },
  );

  test(
    'media reconciliation uses cross-peer fallback only for one unambiguous match',
    () async {
      final sqlite = Directory('${canonical.path}/sqlite')
        ..createSync(recursive: true);
      final db = sqlite3.open('${sqlite.path}/peerlink_chat.sqlite');
      db.execute('''
        CREATE TABLE chat_messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
          message_id TEXT NOT NULL,
          peer_id TEXT NOT NULL,
          timestamp_ms INTEGER NOT NULL,
          payload_json TEXT NOT NULL,
          UNIQUE(peer_id, message_id)
        )
      ''');
      final payload = <String, dynamic>{
        'id': 'unique-id',
        'peerId': 'new-peer',
        'text': 'photo.jpg',
        'fileName': 'photo.jpg',
        'fileSizeBytes': 3,
        'kind': 'file',
        'incoming': true,
        'timestamp': '2026-01-01T00:00:00.000Z',
        'localFilePath': '/old-peer/unique-id-photo.jpg',
      };
      db.execute(
        'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
        ['unique-id', 'new-peer', 1, jsonEncode(payload)],
      );
      db.close();

      final legacyFile = File(
        '${legacy.path}/media/old-peer/unique-id-photo.jpg',
      );
      await legacyFile.parent.create(recursive: true);
      await legacyFile.writeAsBytes([1, 2, 3]);

      await IosMediaReconciliation.reconcile(
        canonicalRoot: canonical,
        sourceRoots: [legacy],
      );

      final restored = sqlite3.open(
        '${canonical.path}/sqlite/peerlink_chat.sqlite',
      );
      try {
        final json =
            jsonDecode(
                  restored
                          .select('SELECT payload_json FROM chat_messages')
                          .single['payload_json']
                      as String,
                )
                as Map<String, dynamic>;
        expect(json['localFilePath'], 'media:v1:old-peer/unique-id-photo.jpg');
      } finally {
        restored.close();
      }
    },
  );
}
