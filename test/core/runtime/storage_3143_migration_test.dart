// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/composition/app_composition_root.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_migration_progress.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/messaging/reliable_pending_operation_store.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../fixtures/storage_3143/legacy_fixture.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  String? failWrite;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (key == failWrite) throw StateError('Injected encryption key failure');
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
  late Legacy3143Fixture fixture;
  late _Secrets secrets;
  late StorageService storage;
  final progress = <StorageMigrationProgress>[];
  StorageService create({void Function(String)? checkpoint}) => StorageService(
    secretStore: secrets,
    rootDirectoryResolver: () async => root,
    migrationPhaseObserver: checkpoint,
    onMigrationProgress: progress.add,
  );
  Database database() {
    final db = sqlite3.open(fixture.file(CanonicalDatabase.relativePath).path);
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('peerlink-3143-');
    fixture = Legacy3143Fixture(root);
    secrets = _Secrets();
    progress.clear();
    storage = create();
  });
  tearDown(() async {
    await storage.dispose();
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
    await root.delete(recursive: true);
  });

  test(
    'first install initializes canonical storage without migration UI',
    () async {
      await storage.init();
      expect(progress, isEmpty);
      expect(storage.getSettings().keys, isEmpty);
      final db = database();
      expect(
        db
            .select('SELECT phase FROM canonical_storage_migration')
            .single['phase'],
        'complete',
      );
      db.close();
      await storage.dispose();
      storage = create();
      await storage.init();
      expect(progress, isEmpty);
    },
  );

  test(
    'completed migration: ten startups and N+1 perform no legacy or media migration',
    () async {
      await fixture.create();
      await storage.init();
      await storage.getSettings().put('afterMigration', 'N+1');
      await storage.dispose();
      final objects = Directory('${root.path}/media/objects');
      final before = <String, DateTime>{};
      await for (final file in objects.list(recursive: true)) {
        if (file is File) before[file.path] = file.lastModifiedSync();
      }
      // A stale platform mutable box must not overwrite canonical state.
      secrets.values['peerlink.settings'] = jsonEncode({'theme': 'stale'});
      secrets.values['peerlink.chats'] = 'invalid legacy history';
      for (var i = 0; i < 10; i++) {
        progress.clear();
        final phases = <String>[];
        final metrics = StorageMaintenanceMetrics();
        storage = StorageService(
          secretStore: secrets,
          rootDirectoryResolver: () async => root,
          onMigrationProgress: progress.add,
          migrationPhaseObserver: phases.add,
          maintenanceMetrics: metrics,
        );
        await storage.init();
        expect(progress, isEmpty, reason: 'startup $i');
        expect(phases, isEmpty);
        expect(metrics.canonicalInventoryRuns, 0);
        expect(metrics.canonicalMediaMigrationRuns, 0);
        expect(metrics.legacyBoxImportRuns, 0);
        expect(metrics.legacyMigrationRuns, 0);
        expect(metrics.groupMigrationRuns, 0);
        expect(metrics.summaryRepairRuns, 0);
        expect(metrics.mediaPruneRuns, 0);
        expect(storage.getSettings().get('theme'), 'dark');
        expect(storage.getSettings().get('afterMigration'), 'N+1');
        final after = <String, DateTime>{};
        await for (final file in objects.list(recursive: true)) {
          if (file is File) after[file.path] = file.lastModifiedSync();
        }
        expect(after, before);
        await storage.dispose();
      }
    },
  );

  test(
    'network bootstrap repeated init keeps verified storage readable',
    () async {
      await fixture.create();
      final metrics = StorageMaintenanceMetrics();
      var rootResolutions = 0;
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async {
          rootResolutions++;
          return root;
        },
        maintenanceMetrics: metrics,
        onMigrationProgress: progress.add,
      );
      await storage.init();
      progress.clear();
      for (var i = 0; i < 10; i++) {
        final repeated = storage.init();
        // UI reads storage while NetworkDependencies awaits the same owner.
        expect(storage.getSettings().get('theme'), 'dark');
        await repeated;
      }
      expect(rootResolutions, 1);
      expect(progress, isEmpty);
      expect(metrics.canonicalInventoryRuns, 1);
      expect(metrics.canonicalMediaMigrationRuns, 1);
      expect(metrics.legacyBoxImportRuns, 1);
      await storage.dispose();
      final db = database();
      db.execute("UPDATE canonical_storage_migration SET phase='corrupt'");
      db.close();
      // Disposing ends the verified lifetime: a new init must read the journal.
      await expectLater(storage.init(), throwsStateError);
      expect(() => storage.getSettings().get('theme'), throwsStateError);
    },
  );

  for (final damage in ['phase', 'row', 'table', 'unavailable']) {
    test(
      'required journal $damage fails closed before migration or Chat',
      () async {
        await fixture.create();
        await storage.init();
        await storage.dispose();
        if (damage == 'unavailable') {
          secrets.values.remove(CanonicalDatabase.keyName);
        } else {
          final db = database();
          switch (damage) {
            case 'phase':
              db.execute(
                "UPDATE canonical_storage_migration SET phase='corrupt'",
              );
            case 'row':
              db.execute('DELETE FROM canonical_storage_migration');
            case 'table':
              db.execute('DROP TABLE canonical_storage_migration');
          }
          db.close();
        }
        progress.clear();
        storage = create();
        await expectLater(storage.init(), throwsStateError);
        expect(progress, isEmpty);
        expect(() => storage.getSettings().get('theme'), throwsStateError);
      },
    );
  }

  for (final checkpoint in [
    'inventory',
    'staging',
    'canonical_promoted',
    'legacy_cleanup',
  ]) {
    test('interrupted $checkpoint resumes with migration UI', () async {
      await fixture.create();
      storage = create(
        checkpoint: (phase) {
          if (phase == checkpoint) throw StateError('Interrupted');
        },
      );
      await expectLater(storage.init(), throwsStateError);
      expect(() => storage.getSettings().get('theme'), throwsStateError);
      await storage.dispose();
      progress.clear();
      storage = create();
      await storage.init();
      expect(
        progress.first.stage,
        checkpoint == 'legacy_cleanup'
            ? StorageMigrationStage.cleanup
            : checkpoint == 'canonical_promoted'
            ? StorageMigrationStage.validation
            : StorageMigrationStage.analysis,
      );
      expect(progress.last.stage, StorageMigrationStage.complete);
      expect(storage.getSettings().get('theme'), 'dark');
    });
  }

  test(
    'overall progress uses confirmed bytes and survives owner recreation',
    () async {
      await fixture.create();
      // A video outweighs all small images. These remain real PLM1 imports.
      final video = fixture.file('media/peer/sample-0.mp4');
      final bytes = List<int>.generate(2 * 1024 * 1024, (i) => i % 251);
      await video.writeAsBytes(bytes);
      fixture.mediaBytes['media/peer/sample-0.mp4'] = bytes;
      var retired = 0;
      storage = create(
        checkpoint: (phase) {
          if (phase == 'media_source_deleted' && ++retired == 2) {
            throw StateError('Interrupted after confirmed source retirement');
          }
        },
      );
      await expectLater(storage.init(), throwsStateError);
      final saved = progress.last;
      expect(saved.mediaTotalBytes, greaterThan(bytes.length));
      final samples = progress.where(
        (p) =>
            p.stage == StorageMigrationStage.transfer &&
            p.overallFraction != null &&
            p.mediaBytes != null,
      );
      for (final p in samples) {
        expect(
          p.overallFraction,
          closeTo(.15 + .45 * p.mediaBytes! / p.mediaTotalBytes!, 1e-9),
        );
      }
      await storage.dispose();
      progress.clear();
      storage = create();
      await storage.init();
      expect(progress.first.overallFraction, saved.overallFraction);
      expect(progress.first.mediaBytes, saved.mediaBytes);
      var last = saved.overallFraction ?? 0;
      for (final p in progress) {
        if (p.overallFraction == null) continue;
        expect(p.overallFraction, greaterThanOrEqualTo(last));
        if (p.stage != StorageMigrationStage.complete) {
          expect(p.overallFraction, lessThan(1));
        }
        last = p.overallFraction!;
      }
      expect(last, 1);
      final measured = progress.where((p) => p.mediaFiles != null).last;
      expect(measured.mediaFiles, measured.mediaTotalFiles);
      expect(measured.mediaBytes, measured.mediaTotalBytes);
    },
  );

  test(
    'final zero-legacy sweep reserves completion; restart stays monotonic',
    () async {
      await fixture.create();
      storage = create(
        checkpoint: (phase) {
          if (phase == 'before_complete') {
            throw StateError('Interrupted before durable complete');
          }
        },
      );
      await expectLater(storage.init(), throwsStateError);
      expect(progress.last.overallFraction, closeTo(.99, 1e-9));
      expect(progress.every((p) => p.overallFraction != 1), isTrue);
      expect(
        File('${root.path}/migration/exclusive-ready-v2').existsSync(),
        isFalse,
      );
      await storage.dispose();
      progress.clear();
      storage = create();
      await storage.init();
      expect(progress.first.overallFraction, closeTo(.99, 1e-9));
      expect(progress.last.overallFraction, 1);
    },
  );

  test(
    'old complete profile has no progress migration or speculative cleanup',
    () async {
      await fixture.create();
      await storage.init();
      await storage.dispose();
      final db = database();
      db.execute('DROP TABLE canonical_storage_progress');
      db.close();
      final unique = fixture.file('media/unclassified/unique.bin');
      await unique.parent.create(recursive: true);
      await unique.writeAsBytes([9, 8, 7]);
      progress.clear();
      storage = create();
      await storage.init();
      expect(progress, isEmpty);
      expect(await unique.readAsBytes(), [9, 8, 7]);
      final reopened = database();
      expect(
        reopened.select(
          "SELECT 1 FROM sqlite_master WHERE name='canonical_storage_progress'",
        ),
        isEmpty,
      );
      reopened.close();
      expect(storage.getSettings().get('theme'), 'dark');
    },
  );

  for (final large in [false, true]) {
    test('frozen 3.14.3 format, large=$large, repeat and N+1', () async {
      await fixture.create(
        textMessages: large ? 5000 : 12,
        mediaCopies: large ? 16 : 1,
      );
      final phases = <String>[];
      storage = create(checkpoint: phases.add);
      await Future.wait([storage.init(), storage.init()]);
      expect(phases.where((s) => s == 'complete'), hasLength(1));
      expect(progress.last.stage, StorageMigrationStage.complete);
      expect(
        progress.where((p) => p.total != null && p.total! > 0),
        isNotEmpty,
      );
      for (final p in progress) {
        expect(p.completed, greaterThanOrEqualTo(0));
        if (p.total != null) expect(p.completed, lessThanOrEqualTo(p.total!));
      }
      final db = database();
      final messages = db
          .select('SELECT payload_json FROM chat_messages')
          .map((r) => jsonDecode(r['payload_json'] as String) as Map)
          .toList();
      expect(messages.length, 2 * ((large ? 5000 : 12) + 4 * (large ? 16 : 1)));
      expect(
        db
            .select('SELECT unread_count FROM chat_summaries')
            .map((r) => r['unread_count']),
        everyElement(3),
      );
      expect(
        db
            .select(
              'SELECT count(*) n FROM canonical_storage_sources WHERE cleaned=0',
            )
            .single['n'],
        0,
      );
      expect(
        db
            .select(
              'SELECT count(*) n FROM media_legacy_sources WHERE cleaned=0',
            )
            .single['n'],
        0,
      );
      db.close();
      for (final message in messages.where((m) => m['fileName'] != null)) {
        final path = message['localFilePath'] as String;
        expect(path, startsWith('media:v2:'));
        final relative = 'media/${message['peerId']}/${message['fileName']}';
        expect(
          await File((await storage.openMedia(path))!).readAsBytes(),
          fixture.mediaBytes[relative],
        );
        expect(message['status'], 'failed');
        expect(message['receiptStatus'], 'pending');
        expect(message['transferId'], startsWith('pending-'));
        final thumbnail = message['thumbnailPath'];
        if (thumbnail != null) expect(thumbnail, startsWith('media:v2:'));
      }
      expect(storage.getContacts().get('peer')['name'], 'Manual name');
      final settings = storage.getSettings();
      final pending = ReliablePendingOperationStore(
        stateBox: settings,
        stateKey: 'reliable.pending_operations.v1',
        log: (_) {},
      );
      await pending.restore();
      expect(pending.snapshot().map((p) => p.operationId), [
        'operation-directPayload',
        'operation-groupPayload',
        'operation-members',
      ]);
      expect(pending.snapshot().map((p) => p.attempts), [3, 3, 2]);
      expect(
        pending.snapshot().map((p) => p.forcePlain),
        everyElement(isFalse),
      );
      expect(
        await ChatDatabaseService.instance.containsDeliveredEnvelope(
          'delivered-fixture',
        ),
        isTrue,
      );
      final group = storage.getGroupMeta().get('state.v1')['group:fixture'];
      for (final avatar in [
        (settings.get('local_avatar_path_v1'), [7, 8, 9]),
        (settings.get('peer_avatars_v1')['peer']['path'], [4, 5, 6]),
        (group['avatarPath'], [5, 6, 7]),
      ]) {
        expect(avatar.$1, startsWith('media:v2:'));
        expect(
          await File(
            (await storage.openMedia(avatar.$1 as String))!,
          ).readAsBytes(),
          avatar.$2,
        );
      }
      expect(
        storage.getGroupMeta().get('state.v1')['group:fixture']['members'],
        ['peer', 'self'],
      );
      expect(
        secrets.values['peerlink.identity.private_key'],
        'fixture-private-key',
      );
      expect(
        storage.getGroupKeys().get('peerlink.group_key.v2.group:fixture'),
        isNotNull,
      );
      expect(secrets.values['peerlink.group_keys'], isNull);
      expect(fixture.file('sqlite/peerlink_chat.sqlite').existsSync(), isFalse);
      for (final path in fixture.mediaBytes.keys) {
        expect(fixture.file(path).existsSync(), isFalse);
      }
      final keys = Map<String, String>.from(secrets.values);
      await storage.getSettings().put('next-version', 'retained');
      await storage.dispose();
      phases.clear();
      storage = create(checkpoint: phases.add);
      await storage.init();
      expect(phases, isEmpty);
      expect(secrets.values, keys);
      expect(storage.getSettings().get('next-version'), 'retained');
      await storage.dispose();
      storage = create();
      await storage.initLightweight();
      expect(storage.getSettings().get('next-version'), 'retained');
      final restored = ReliablePendingOperationStore(
        stateBox: storage.getSettings(),
        stateKey: 'reliable.pending_operations.v1',
        log: (_) {},
      );
      await restored.restore();
      expect(
        restored.snapshot().map((p) => p.toJson()),
        pending.snapshot().map((p) => p.toJson()),
      );
      expect(
        await ChatDatabaseService.instance.containsDeliveredEnvelope(
          'delivered-fixture',
        ),
        isTrue,
      );
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fault in ['disk_full', 'encryption', 'corrupt_ciphertext']) {
    test(
      '$fault blocks access and preserves source; retry completes',
      () async {
        await fixture.create();
        String? corruptPath;
        List<int>? validCiphertext;
        storage = create(
          checkpoint: (phase) {
            if (fault == 'disk_full' && phase == 'media_encrypted') {
              throw const FileSystemException(
                'Injected no space',
                '',
                OSError('No space', 28),
              );
            }
            if (fault == 'corrupt_ciphertext' &&
                phase == 'references_migrated') {
              final db = database();
              final id = db
                  .select('SELECT id FROM media_objects LIMIT 1')
                  .single['id'];
              db.close();
              final files = Directory(
                '${root.path}/media/objects',
              ).listSync(recursive: true).whereType<File>();
              final file = files.firstWhere(
                (f) => f.path.contains(id as String),
              );
              corruptPath = file.path;
              validCiphertext = file.readAsBytesSync();
              final broken = List<int>.from(validCiphertext!);
              broken[broken.length - 1] ^= 1;
              file.writeAsBytesSync(broken);
            }
          },
        );
        if (fault == 'encryption') secrets.failWrite = 'peerlink.media.key.v1';
        await expectLater(
          storage.init(),
          throwsA(anyOf(isA<Exception>(), isA<Error>())),
        );
        expect(() => storage.getSettings().get('theme'), throwsStateError);
        expect(
          progress.any((p) => p.stage == StorageMigrationStage.complete),
          isFalse,
        );
        expect(
          fixture.file('sqlite/peerlink_chat.sqlite').existsSync(),
          isTrue,
        );
        for (final entry in fixture.mediaBytes.entries) {
          expect(fixture.file(entry.key).readAsBytesSync(), entry.value);
        }
        await storage.dispose();
        secrets.failWrite = null;
        if (corruptPath != null) {
          File(corruptPath!).writeAsBytesSync(validCiphertext!);
        }
        storage = create();
        await storage.init();
        expect(progress.last.stage, StorageMigrationStage.complete);
      },
    );
  }

  test('two distinct workers serialize one migration', () async {
    await fixture.create();
    final phases = <String>[];
    storage = create(checkpoint: phases.add);
    final second = create(checkpoint: phases.add);
    try {
      await Future.wait([storage.init(), second.init()]);
      expect(phases.where((p) => p == 'complete'), hasLength(1));
      expect(storage.getSettings().get('theme'), 'dark');
      expect(second.getSettings().get('theme'), 'dark');
    } finally {
      await second.dispose();
    }
  });

  test('3.14.3 committed WAL participates in encrypted export', () async {
    await fixture.create();
    final legacy = sqlite3.open(
      fixture.file('sqlite/peerlink_chat.sqlite').path,
    );
    var closed = false;
    try {
      legacy.execute('PRAGMA journal_mode=WAL');
      legacy.execute('PRAGMA wal_autocheckpoint=0');
      fixture.insert(legacy, {
        ...fixture.message('peer', 'committed-wal', 99),
        'isRead': true,
      });
      expect(
        fixture.file('sqlite/peerlink_chat.sqlite-wal').lengthSync(),
        greaterThan(0),
      );
      storage = create(
        checkpoint: (phase) {
          if (phase == 'database_prepared') {
            legacy.close();
            closed = true;
          }
        },
      );
      await storage.init();
      final db = database();
      expect(
        db.select(
          "SELECT 1 FROM chat_messages WHERE message_id='committed-wal'",
        ),
        hasLength(1),
      );
      db.close();
      for (final suffix in ['', '-wal', '-shm']) {
        expect(
          fixture.file('sqlite/peerlink_chat.sqlite$suffix').existsSync(),
          isFalse,
        );
      }
    } finally {
      if (!closed) legacy.close();
    }
  });

  test('headless cannot migrate an untouched baseline', () async {
    await fixture.create();
    await expectLater(storage.initLightweight(), throwsStateError);
    expect(secrets.values, isEmpty);
    expect(fixture.file('sqlite/peerlink_chat.sqlite').existsSync(), isTrue);
    expect(progress, isEmpty);
  });

  test(
    'root preparation failure publishes no unconfirmed migration or readiness',
    () async {
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async =>
            throw StateError('Injected root failure'),
        onMigrationProgress: progress.add,
      );
      await expectLater(storage.init(), throwsStateError);
      expect(progress, isEmpty);
      expect(() => storage.getSettings().get('theme'), throwsStateError);
      expect(secrets.values, isEmpty);
    },
  );

  test('composition disposes failed owner before retry', () async {
    await fixture.create();
    var disposed = false;
    storage = _FailedStorage(onDispose: () => disposed = true);
    final composition = AppCompositionRoot(storageFactory: () => storage);
    await expectLater(composition.createBaseDependencies(), throwsStateError);
    expect(disposed, isTrue);
  });
}

class _FailedStorage extends StorageService {
  _FailedStorage({required this.onDispose});
  final void Function() onDispose;
  @override
  Future<void> init() async => throw StateError('Injected startup failure');
  @override
  Future<void> dispose() async => onDispose();
}
