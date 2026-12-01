import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'concurrent stale box writers preserve every independent mutation',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-storage-concurrency-',
      );
      final foreground = StorageService(
        rootDirectoryResolver: () async => root,
      );
      final headless = StorageService(rootDirectoryResolver: () async => root);

      try {
        await foreground.init();
        await headless.initLightweight();
        final foregroundSettings = foreground.getSettings();
        final headlessSettings = headless.getSettings();

        await Future.wait([
          () async {
            for (var index = 0; index < 1000; index += 1) {
              await foregroundSettings.put('foreground-$index', index);
            }
          }(),
          () async {
            for (var index = 0; index < 1000; index += 1) {
              await headlessSettings.put('headless-$index', index);
            }
          }(),
        ]);

        await StorageService.resetForTesting();
        final reopened = StorageService(
          rootDirectoryResolver: () async => root,
        );
        await reopened.initLightweight();
        final settings = reopened.getSettings();
        for (var index = 0; index < 1000; index += 1) {
          expect(settings.get('foreground-$index'), index);
          expect(settings.get('headless-$index'), index);
        }
        final secureDirectory = Directory('${root.path}/secure_storage');
        expect(
          secureDirectory.listSync().whereType<File>().where(
            (file) => file.path.endsWith('.tmp'),
          ),
          isEmpty,
        );
      } finally {
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'different boxes share the SQLite writer queue without UI blocking',
    () async {
      final root = await Directory.systemTemp.createTemp('peerlink-cross-box-');
      final storage = StorageService(rootDirectoryResolver: () async => root);
      try {
        await storage.init();
        await Future.wait([
          storage.getCalls().put('items', <String>['missed']),
          storage.getSettings().put('badge', 1),
          storage.getGroupMeta().put('state', <String, dynamic>{'version': 1}),
        ]);
        expect(await storage.getCalls().readLatest('items'), ['missed']);
        expect(await storage.getSettings().readLatest('badge'), 1);
        expect(await storage.getGroupMeta().readLatest('state'), {
          'version': 1,
        });
      } finally {
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'busy commit yields and completes without repeating a box mutation',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-box-commit-busy-',
      );
      final storage = StorageService(rootDirectoryResolver: () async => root);
      await storage.init();
      await storage.getSettings().put('counter', 0);
      final reader = sqlite.sqlite3.open(
        '${root.path}/secure_storage/box_mutations.sqlite',
      );
      reader.execute('BEGIN');
      reader.select('SELECT * FROM sqlite_master');
      var released = false;
      var ticks = 0;
      var mutations = 0;
      final heartbeat = Timer.periodic(
        const Duration(milliseconds: 10),
        (_) => ticks++,
      );
      final release = Timer(const Duration(milliseconds: 150), () {
        reader.execute('COMMIT');
        released = true;
      });
      try {
        await storage.getSettings().update('counter', (value) {
          mutations++;
          return (value as int) + 1;
        });
        expect(released, isTrue);
        expect(ticks, greaterThan(3));
        expect(mutations, 1);
        expect(await storage.getSettings().readLatest('counter'), 1);
      } finally {
        heartbeat.cancel();
        release.cancel();
        if (!released) reader.execute('ROLLBACK');
        reader.close();
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'busy external writer yields to event loop until the lock is released',
    () async {
      final root = await Directory.systemTemp.createTemp('peerlink-box-busy-');
      final storage = StorageService(rootDirectoryResolver: () async => root);
      await storage.init();
      final writer = sqlite.sqlite3.open(
        '${root.path}/secure_storage/box_mutations.sqlite',
      );
      writer.execute('BEGIN IMMEDIATE');
      var released = false;
      var ticks = 0;
      final heartbeat = Timer.periodic(
        const Duration(milliseconds: 10),
        (_) => ticks++,
      );
      final release = Timer(const Duration(milliseconds: 150), () {
        writer.execute('COMMIT');
        released = true;
      });
      final elapsed = Stopwatch()..start();
      try {
        await storage.getSettings().put('badge', 1);
        expect(released, isTrue);
        expect(ticks, greaterThan(3));
        expect(elapsed.elapsed, lessThan(const Duration(seconds: 2)));
        expect(await storage.getSettings().readLatest('badge'), 1);
      } finally {
        heartbeat.cancel();
        release.cancel();
        if (!released) writer.execute('ROLLBACK');
        writer.close();
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );

  test('orphan temporary files do not prevent lightweight startup', () async {
    final root = await Directory.systemTemp.createTemp(
      'peerlink-storage-orphan-temp-',
    );
    final storage = StorageService(rootDirectoryResolver: () async => root);

    try {
      await storage.init();
      await storage.getSettings().put('relay_servers', <String>[
        'https://relay.example',
      ]);
      await File(
        '${root.path}/secure_storage/peerlink.settings.json.interrupted.tmp',
      ).writeAsString('{not-json');

      await StorageService.resetForTesting();
      final reopened = StorageService(rootDirectoryResolver: () async => root);
      await reopened.initLightweight();

      expect(reopened.getSettings().get('relay_servers'), <String>[
        'https://relay.example',
      ]);
    } finally {
      await StorageService.resetForTesting();
      await root.delete(recursive: true);
    }
  });

  test('separate isolates preserve independent box mutations', () async {
    final root = await Directory.systemTemp.createTemp(
      'peerlink-storage-isolate-concurrency-',
    );

    try {
      final initial = StorageService(rootDirectoryResolver: () async => root);
      await initial.init();
      final key = (await initial.secretStore.read(CanonicalDatabase.keyName))!;
      await initial.dispose();
      await Future.wait([
        Isolate.run(() => _writeSettings(root.path, 'foreground', key)),
        Isolate.run(() => _writeSettings(root.path, 'headless', key)),
      ]);

      await StorageService.resetForTesting();
      final reopened = StorageService(rootDirectoryResolver: () async => root);
      await reopened.init();
      for (var index = 0; index < 100; index += 1) {
        expect(reopened.getSettings().get('foreground-$index'), index);
        expect(reopened.getSettings().get('headless-$index'), index);
      }
    } finally {
      await StorageService.resetForTesting();
      await root.delete(recursive: true);
    }
  });

  test('concurrent group control updates preserve separate groups', () async {
    final root = await Directory.systemTemp.createTemp(
      'peerlink-storage-group-control-',
    );
    final foreground = StorageService(rootDirectoryResolver: () async => root);
    final headless = StorageService(rootDirectoryResolver: () async => root);

    try {
      await foreground.init();
      await headless.initLightweight();
      const key = 'group_state';
      await Future.wait([
        foreground.getGroupMeta().update(key, (raw) {
          final groups = raw is Map
              ? Map<String, dynamic>.from(raw)
              : <String, dynamic>{};
          groups['group:foreground'] = <String, dynamic>{'version': 1};
          return groups;
        }),
        headless.getGroupMeta().update(key, (raw) {
          final groups = raw is Map
              ? Map<String, dynamic>.from(raw)
              : <String, dynamic>{};
          groups['group:headless'] = <String, dynamic>{'version': 2};
          return groups;
        }),
      ]);

      await StorageService.resetForTesting();
      final reopened = StorageService(rootDirectoryResolver: () async => root);
      await reopened.initLightweight();
      expect(reopened.getGroupMeta().get(key), <String, dynamic>{
        'group:foreground': <String, dynamic>{'version': 1},
        'group:headless': <String, dynamic>{'version': 2},
      });
    } finally {
      await StorageService.resetForTesting();
      await root.delete(recursive: true);
    }
  });
}

Future<void> _writeSettings(String rootPath, String prefix, String key) async {
  ApplicationPersistence.resetForTesting();
  await ApplicationPersistence.initialize(
    directory: Directory('$rootPath/secure_storage'),
  );
  final state = CanonicalApplicationState();
  await state.openCanonical(
    legacyDirectory: Directory('$rootPath/secure_storage'),
    databasePath: '$rootPath/database/peerlink.sqlite',
    encryptionKey: key,
    foreground: false,
  );
  for (var index = 0; index < 100; index += 1) {
    await state.mutateBox(
      'peerlink.settings',
      (settings) => settings['$prefix-$index'] = index,
    );
  }
}
