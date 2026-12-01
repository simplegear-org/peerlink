// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';
import 'package:sqlite3/sqlite3.dart';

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
  const messages = ChatDatabaseChatMessageStore();
  late Directory sandbox;
  late Directory root;
  late _Secrets secrets;
  late StorageService storage;
  final phases = <String>[];

  StorageService create() => StorageService(
    secretStore: secrets,
    rootDirectoryResolver: () async => root,
    migrationPhaseObserver: phases.add,
  );
  File source(String name) => File('${root.path}/$name');
  Database database() {
    final db = sqlite3.open(source(CanonicalDatabase.relativePath).path);
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  Map<String, dynamic> row(String peer, String id, {String? path}) => {
    'id': id,
    'peerId': peer,
    'timestamp': DateTime.utc(2026).toIso8601String(),
    'incoming': false,
    'text': path == null ? 'private fixture $id' : 'private.jpg',
    if (path != null) ...{
      'fileName': 'private.jpg',
      'fileSizeBytes': 3,
      'localFilePath': path,
    },
  };

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('canonical-next-build-');
    root = Directory('${sandbox.path}/container-A/peerlink');
    secrets = _Secrets();
    phases.clear();
    storage = create();
    final legacy = source('sqlite/peerlink_chat.sqlite');
    await legacy.parent.create(recursive: true);
    await ChatDatabaseService.initializePlaintextForTesting(
      directory: legacy.parent.path,
    );
    for (final peer in ['peer', 'group:fixture']) {
      final media = source('media/$peer/legacy.jpg');
      await media.parent.create(recursive: true);
      await media.writeAsBytes([1, 2, 3]);
      await ChatDatabaseService.instance.replaceMessages(peer, [
        row(peer, 'legacy-text'),
        row(peer, 'legacy-media', path: media.path),
      ]);
    }
    await ChatDatabaseService.resetForTesting();
    for (final entry in {
      'settings': {
        'theme': 'dark',
        'local_avatar_bytes_b64_v1': base64Encode([7, 8, 9]),
      },
      'contacts': {
        'peer': {'name': 'Manual fixture name'},
      },
      'calls': {
        'fixture-call': {'duration': 12, 'incoming': true},
      },
      'group_meta': {
        'state.v1': {
          'group:fixture': {'name': 'Private fixture group'},
        },
      },
    }.entries) {
      final file = source('secure_storage/peerlink.${entry.key}.json');
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(entry.value));
    }
    storage = create();
  });

  tearDown(() async {
    await storage.dispose();
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
    await sandbox.delete(recursive: true);
  });

  for (final relocate in [false, true]) {
    test('N+1 preserves old and new state; root relocation=$relocate', () async {
      await storage.init();
      expect(phases, contains('complete'));
      final oldDirect = await messages.read('peer');
      final oldGroup = await messages.read('group:fixture');
      final oldMediaPath =
          oldDirect.singleWhere(
                (message) => message['id'] == 'legacy-media',
              )['localFilePath']
              as String;
      final oldMedia = storage.mediaPaths.encode(oldMediaPath)!;
      final sharedMedia = oldGroup.singleWhere(
        (message) => message['id'] == 'legacy-media',
      )['localFilePath'];
      expect(oldMedia, startsWith('media:v2:'));
      expect(storage.mediaPaths.encode(sharedMedia as String), oldMedia);
      final oldGroupStored = oldGroup
          .map((message) => storage.mediaPaths.message(message, persist: true))
          .toList();
      expect(await source('sqlite/peerlink_chat.sqlite').exists(), isFalse);
      expect(
        await source('secure_storage/peerlink.settings.json').exists(),
        isFalse,
      );
      final avatar =
          storage.getSettings().get('local_avatar_path_v1') as String;

      final created = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'new-media',
        fileName: 'new.jpg',
        bytes: [4, 5, 6],
      );
      final locator = storage.mediaPaths.encode(created)!;
      await messages.upsert('peer', [
        row('peer', 'new-text'),
        row('peer', 'new-media', path: locator),
      ]);
      await storage.getSettings().put('theme', 'light');
      final keys = Map<String, String>.from(secrets.values);
      final cipher = await File(created).readAsBytes();
      final plain = (await storage.openMedia(locator))!;
      expect(await File(plain).readAsBytes(), [4, 5, 6]);
      await storage.dispose();
      expect(await File(plain).exists(), isFalse);
      if (relocate) {
        final next = Directory('${sandbox.path}/container-B');
        await root.parent.rename(next.path);
        root = Directory('${next.path}/peerlink');
      }
      phases.clear();
      storage = create();
      await storage.init();
      expect(
        phases,
        isEmpty,
        reason: 'Completed migration must not reimport sources',
      );
      expect(
        secrets.values,
        keys,
        reason: 'Updates must preserve existing keys',
      );
      expect(await messages.count('peer'), 4);
      expect(
        (await messages.read('group:fixture'))
            .map(
              (message) => storage.mediaPaths.message(message, persist: true),
            )
            .toList(),
        oldGroupStored,
      );
      expect(storage.getSettings().get('theme'), 'light');
      expect(storage.getContacts().get('peer'), {
        'name': 'Manual fixture name',
      });
      expect(storage.getCalls().get('fixture-call'), {
        'duration': 12,
        'incoming': true,
      });
      expect((storage.getGroupMeta().get('state.v1') as Map)['group:fixture'], {
        'name': 'Private fixture group',
      });
      expect(
        await File(storage.mediaPaths.resolve(locator)!).readAsBytes(),
        cipher,
      );
      for (final sample in [
        (oldMedia, [1, 2, 3]),
        (locator, [4, 5, 6]),
        (avatar, [7, 8, 9]),
      ]) {
        expect(
          await File((await storage.openMedia(sample.$1))!).readAsBytes(),
          sample.$2,
        );
      }
      final db = database();
      try {
        expect(
          db
              .select(
                'SELECT phase FROM canonical_storage_migration WHERE version=2',
              )
              .single['phase'],
          'complete',
        );
        expect(
          db.select('SELECT count(*) AS n FROM media_objects').single['n'],
          3,
        );
        expect(
          db
              .select(
                'SELECT count(*) AS n FROM canonical_storage_sources WHERE cleaned=0',
              )
              .single['n'],
          0,
        );
        expect(db.select('PRAGMA integrity_check').single.values, ['ok']);
      } finally {
        db.close();
      }
      await storage.dispose();
      storage = create();
      await storage.initLightweight();
      expect(await messages.count('peer'), 4);
      expect(await File((await storage.openMedia(locator))!).readAsBytes(), [
        4,
        5,
        6,
      ]);
    });
  }

  test(
    '10k encrypted history pages survive next foreground and headless open',
    () async {
      await storage.init();
      final rows = List.generate(
        10000,
        (index) => {
          ...row('history', 'history-$index'),
          'timestamp': DateTime.utc(
            2026,
          ).add(Duration(seconds: index)).toIso8601String(),
        },
      );
      await messages.write('history', rows);
      await storage.dispose();
      storage = create();
      await storage.init();
      expect(await messages.count('history'), 10000);
      final newest = await messages.readPage('history', 0, 50);
      expect(
        newest.map((message) => message['id']),
        List.generate(50, (index) => 'history-${9950 + index}'),
      );
      final older = await messages.readPage('history', 50, 50);
      expect(older.last['id'], 'history-9949');
      await storage.dispose();
      storage = create();
      await storage.initLightweight();
      expect(await messages.readPage('history', 0, 50), newest);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
