// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_migration_progress.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/ui/widgets/storage_startup_gate.dart';

import '../fixtures/storage_3143/legacy_fixture.dart';

class _PausedSecrets implements SecretStore {
  final values = <String, String>{};
  final paused = Completer<void>();
  final release = Completer<void>();
  bool fail = false;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (key == 'peerlink.media.key.v1' && !paused.isCompleted) {
      paused.complete();
      await release.future;
      if (fail) throw StateError('Injected key failure');
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  for (final fail in [false, true]) {
    testWidgets(
      'actual storage → gate; failure=$fail; retry releases Chat only after cleanup',
      (tester) async {
        late Directory root;
        late StorageService storage;
        late _PausedSecrets secrets;
        final progress = ValueNotifier<StorageMigrationProgress?>(null);
        var failed = false;
        var ready = false;
        var chatBuilds = 0;
        Object? storageError;
        StorageService create() => StorageService(
          secretStore: secrets,
          rootDirectoryResolver: () async => root,
          onMigrationProgress: (p) => progress.value = p,
        );
        Future<void> initialize() async {
          try {
            await storage.init();
            ready = true;
          } catch (error) {
            storageError = error;
            failed = true;
          }
        }

        late Future<void> initialization;
        await tester.runAsync(() async {
          secrets = _PausedSecrets()..fail = fail;
          root = await Directory.systemTemp.createTemp(
            'peerlink-gate-integration-',
          );
          await Legacy3143Fixture(root).create();
          storage = create();
          initialization = initialize();
          await Future.any([
            secrets.paused.future,
            initialization.then((_) {
              if (!secrets.paused.isCompleted) {
                throw StateError('Storage failed before pause: $storageError');
              }
            }),
          ]).timeout(const Duration(seconds: 20));
        });
        addTearDown(() async {
          await storage.dispose();
          await root.delete(recursive: true);
          progress.dispose();
        });
        Widget app() => MaterialApp(
          home: ValueListenableBuilder<StorageMigrationProgress?>(
            valueListenable: progress,
            builder: (_, current, _) => StorageStartupGate(
              progress: current,
              failed: failed,
              ready: ready,
              onRetry: () {},
              readyBuilder: (_) {
                chatBuilds++;
                return const Text('Chat');
              },
              waitingBuilder: (_) => const Text('Waiting'),
            ),
          ),
        );
        await tester.pumpWidget(app());
        expect(chatBuilds, 0);
        expect(
          find.text('Подготавливаем защищённое хранилище'),
          findsOneWidget,
        );
        await tester.runAsync(() async {
          secrets.release.complete();
          await initialization;
        });
        await tester.pumpWidget(app());
        await tester.pump();
        if (fail) {
          expect(find.text('Повторить'), findsOneWidget);
          expect(chatBuilds, 0);
          expect(
            File('${root.path}/sqlite/peerlink_chat.sqlite').existsSync(),
            isTrue,
          );
          await tester.runAsync(() async {
            await storage.dispose();
            failed = false;
            storage = create();
            await initialize();
          });
          await tester.pumpWidget(app());
          await tester.pump();
        }
        expect(progress.value!.stage, StorageMigrationStage.complete);
        expect(find.text('Chat'), findsOneWidget);
        expect(
          File('${root.path}/sqlite/peerlink_chat.sqlite').existsSync(),
          isFalse,
        );
        expect(storage.getSettings().get('theme'), 'dark');
      },
    );
  }
}
