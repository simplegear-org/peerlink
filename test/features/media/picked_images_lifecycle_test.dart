// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/security/secret_store.dart';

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
  const name = 'image_01234567-0123-0123-0123-0123456789ab_123.jpg';
  late Directory container;
  late Directory root;
  late File source;
  late StorageService storage;
  late _Secrets secrets;
  Database database() {
    final db = sqlite3.open('${root.path}/database/peerlink.sqlite');
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  void message(
    Database db,
    String id, {
    String? path,
    bool incoming = false,
    String filename = name,
    int size = 3,
  }) {
    db.execute(
      'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, 1, ?)',
      [
        id,
        'peer',
        jsonEncode({
          'id': id,
          'peerId': 'peer',
          'incoming': incoming,
          'fileName': filename,
          'fileSizeBytes': size,
          'localFilePath': path,
        }),
      ],
    );
  }

  Future<void> restart({bool migration = false}) async {
    await storage.dispose();
    if (migration) {
      // Legacy fixtures explicitly model an unfinished authoritative migration.
      // Complete startup must never rediscover/reimport these inputs.
      final db = database();
      db.execute("UPDATE canonical_storage_migration SET phase='staging'");
      db.close();
    }
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await storage.init();
  }

  setUp(() async {
    container = await Directory.systemTemp.createTemp('picker-lifecycle-');
    root = Directory('${container.path}/Library/Application Support/peerlink');
    source = File('${container.path}/Documents/picked_images/$name');
    await source.parent.create(recursive: true);
    secrets = _Secrets();
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await storage.init();
    await source.parent.create(recursive: true);
    await source.writeAsBytes([1, 2, 3]);
  });
  tearDown(() async {
    await storage.dispose();
    await container.delete(recursive: true);
  });

  test(
    'nested legacy picker bytes block final cleanup without recursive purge',
    () async {
      await source.delete();
      final unknown = File('${source.parent.path}/nested/unknown.bin')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync([42]);
      await expectLater(restart(migration: true), throwsStateError);
      expect(unknown.readAsBytesSync(), [42]);
    },
  );

  test(
    'inventory recovers known outgoing source across UUID and deduplicates',
    () async {
      final canonical = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'existing',
        fileName: name,
        bytes: [1, 2, 3],
      );
      final db = database();
      message(db, 'existing', path: storage.mediaPaths.encode(canonical));
      message(
        db,
        'missing',
        path: '/old-container/Documents/picked_images/$name',
      );
      db.close();
      await storage.getSettings().put('pending_picker', {
        'localFilePath': source.path,
      });
      await restart(migration: true);
      expect(await source.exists(), isFalse);
      final check = database();
      expect(
        check.select('SELECT COUNT(*) AS n FROM media_objects').single['n'],
        1,
      );
      final rows = check.select('SELECT media_id FROM message_attachments');
      expect(rows.length, 2);
      expect(rows[0]['media_id'], rows[1]['media_id']);
      expect(
        check
            .select('SELECT state FROM media_picker_inventory')
            .single['state'],
        'cleaned',
      );
      check.close();
      expect(
        (storage.getSettings().get('pending_picker') as Map)['localFilePath'],
        storage.mediaPaths.encode(canonical),
      );
      await restart();
      expect(await File(canonical).exists(), isTrue);
    },
  );

  test(
    'unknown, incoming, size mismatch, generic name and symlink stay intact',
    () async {
      final generic = File('${source.parent.path}/photo.jpg')
        ..writeAsBytesSync([1, 2, 3]);
      final link = Link(
        '${source.parent.path}/image_aaaaaaaa-0123-0123-0123-0123456789ab_1.jpg',
      );
      await link.create(source.path);
      final db = database();
      message(db, 'incoming', path: source.path, incoming: true);
      message(db, 'wrong-size', size: 4);
      message(db, 'generic', filename: 'photo.jpg', path: generic.path);
      db.close();
      await restart();
      expect(await source.exists(), isTrue);
      expect(await generic.exists(), isTrue);
      expect(await link.exists(), isTrue);
      final check = database();
      expect(
        check.select('SELECT COUNT(*) AS n FROM media_objects').single['n'],
        0,
      );
      check.close();
    },
  );

  test(
    'conflicting same-size picker is archived without replacing committed media',
    () async {
      final path = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'conflict',
        fileName: name,
        bytes: [3, 2, 1],
      );
      final db = database();
      message(db, 'conflict', path: storage.mediaPaths.encode(path));
      db.close();
      await restart(migration: true);
      expect(await source.exists(), isFalse);
      final check = database();
      late String archivedId;
      try {
        archivedId =
            check
                    .select(
                      "SELECT media_id FROM media_references WHERE owner='_migration_recovery' AND attachment GLOB 'picker:*'",
                    )
                    .single['media_id']
                as String;
        expect(
          check
              .select('SELECT phase FROM canonical_storage_migration')
              .single['phase'],
          'complete',
        );
      } finally {
        check.close();
      }
      expect(
        await File(
          (await storage.openMedia('media:v2:$archivedId'))!,
        ).readAsBytes(),
        [1, 2, 3],
      );
      await restart();
      expect(
        await File(
          (await storage.openMedia('media:v2:$archivedId'))!,
        ).readAsBytes(),
        [1, 2, 3],
      );
      expect(await File((await storage.openMedia(path))!).readAsBytes(), [
        3,
        2,
        1,
      ]);
    },
  );

  test(
    'save retains plaintext until message commit, then restart resumes cleanup',
    () async {
      final path = await storage.saveMediaFile(
        peerId: 'peer',
        messageId: 'queued',
        fileName: name,
        sourcePath: source.path,
      );
      await storage.cleanupPickedMedia();
      expect(await source.exists(), isTrue);
      final db = database();
      message(db, 'queued', path: storage.mediaPaths.encode(path));
      db.close();
      await restart();
      expect(await source.exists(), isFalse);
      expect(await File((await storage.openMedia(path))!).readAsBytes(), [
        1,
        2,
        3,
      ]);
    },
  );

  test('restart resumes deletion completed before journal commit', () async {
    final path = await storage.saveMediaFile(
      peerId: 'peer',
      messageId: 'queued',
      fileName: name,
      sourcePath: source.path,
    );
    final db = database();
    message(db, 'queued', path: storage.mediaPaths.encode(path));
    db.close();
    await source.delete();
    await restart();
    final check = database();
    expect(
      check.select('SELECT cleaned FROM media_legacy_sources WHERE source=?', [
        source.path,
      ]).single['cleaned'],
      1,
    );
    check.close();
    expect(await File((await storage.openMedia(path))!).readAsBytes(), [
      1,
      2,
      3,
    ]);
  });

  test(
    'complete startup recovers only sixteen journaled picker sources',
    () async {
      final sources = <File>[];
      for (var i = 0; i < 17; i++) {
        final file = File('${source.parent.path}/queued-$i.jpg');
        await file.writeAsBytes([1, 2, 3]);
        sources.add(file);
        final path = await storage.saveMediaFile(
          peerId: 'peer',
          messageId: 'bounded-$i',
          fileName: 'queued-$i.jpg',
          sourcePath: file.path,
        );
        final db = database();
        message(db, 'bounded-$i', path: storage.mediaPaths.encode(path));
        db.close();
      }
      await restart();
      expect(sources.where((file) => file.existsSync()), hasLength(1));
      final db = database();
      expect(
        db
            .select('SELECT phase FROM canonical_storage_migration')
            .single['phase'],
        'complete',
      );
      db.close();
      // The unjournaled original is never discovered by an ordinary startup.
      expect(await source.exists(), isTrue);
      await restart();
      expect(sources.where((file) => file.existsSync()), isEmpty);
      expect(await source.exists(), isTrue);
    },
  );

  test('changed source fails cleanup and remains recoverable', () async {
    final path = await storage.saveMediaFile(
      peerId: 'peer',
      messageId: 'queued',
      fileName: name,
      sourcePath: source.path,
    );
    final db = database();
    message(db, 'queued', path: storage.mediaPaths.encode(path));
    db.close();
    await source.writeAsBytes([4, 5, 6]);
    await expectLater(storage.cleanupPickedMedia(), throwsStateError);
    expect(await source.readAsBytes(), [4, 5, 6]);
    await source.writeAsBytes([1, 2, 3]);
    await storage.cleanupPickedMedia();
    expect(await source.exists(), isFalse);
  });

  test(
    'failed attachment transaction retains original and restart retries',
    () async {
      final db = database();
      message(db, 'missing');
      db.execute(
        "CREATE TRIGGER fail_picker BEFORE UPDATE ON chat_messages BEGIN SELECT RAISE(ABORT, 'fixture'); END",
      );
      db.close();
      await expectLater(restart(migration: true), throwsA(anything));
      expect(await source.exists(), isTrue);
      final repair = database();
      repair.execute('DROP TRIGGER fail_picker');
      repair.close();
      await restart();
      expect(await source.exists(), isFalse);
    },
  );
}
