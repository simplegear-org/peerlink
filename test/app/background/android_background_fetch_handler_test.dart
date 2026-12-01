import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/android_background_fetch_handler.dart';
import 'package:peerlink/app/background/headless_message_runtime_owner.dart';
import 'package:peerlink/app/composition/headless_message_runtime.dart';
import 'package:peerlink/core/runtime/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('timeout disposes the idle minimal runtime and finishes once', () async {
    final directory = await Directory.systemTemp.createTemp(
      'peerlink-background-fetch-',
    );
    final storage = StorageService();
    await storage.initForTesting(rootDirectory: directory);
    final owner = HeadlessMessageRuntimeOwner(
      storageFactory: () => storage,
      runtimeFactory: (storage) =>
          HeadlessMessageRuntime.create(storage: storage),
      idleTimeout: const Duration(minutes: 1),
    );
    final finished = <String>[];
    HeadlessMessageRuntime? runtime;

    try {
      await owner.use((value) async {
        runtime = value;
      });

      await runAndroidBackgroundFetchHeadlessTask(
        taskId: 'timeout-task',
        timeout: true,
        owner: owner,
        finish: finished.add,
      );

      expect(finished, <String>['timeout-task']);
      expect(runtime!.isDisposed, isTrue);
    } finally {
      await owner.dispose();
      await StorageService.resetForTesting();
      await directory.delete(recursive: true);
    }
  });

  test('minimal catch-up always finishes the background task', () async {
    final directory = await Directory.systemTemp.createTemp(
      'peerlink-background-fetch-catchup-',
    );
    final storage = StorageService();
    await storage.initForTesting(rootDirectory: directory);
    final owner = HeadlessMessageRuntimeOwner(
      storageFactory: () => storage,
      runtimeFactory: (storage) =>
          HeadlessMessageRuntime.create(storage: storage),
      idleTimeout: const Duration(minutes: 1),
    );
    final finished = <String>[];

    try {
      await runAndroidBackgroundFetchHeadlessTask(
        taskId: 'catch-up-task',
        timeout: false,
        owner: owner,
        finish: finished.add,
      );

      expect(finished, <String>['catch-up-task']);
    } finally {
      await owner.dispose();
      await StorageService.resetForTesting();
      await directory.delete(recursive: true);
    }
  });

  test(
    'timeout defers disposal until another active callback releases',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'peerlink-background-fetch-deferred-dispose-',
      );
      final storage = StorageService();
      await storage.initForTesting(rootDirectory: directory);
      final owner = HeadlessMessageRuntimeOwner(
        storageFactory: () => storage,
        runtimeFactory: (storage) =>
            HeadlessMessageRuntime.create(storage: storage),
        idleTimeout: const Duration(minutes: 1),
      );
      final release = Completer<void>();
      final started = Completer<HeadlessMessageRuntime>();
      final finished = <String>[];

      try {
        final activeUse = owner.use((runtime) async {
          started.complete(runtime);
          await release.future;
        });
        final runtime = await started.future;

        await runAndroidBackgroundFetchHeadlessTask(
          taskId: 'deferred-timeout-task',
          timeout: true,
          owner: owner,
          finish: finished.add,
        );

        expect(finished, <String>['deferred-timeout-task']);
        expect(runtime.isDisposed, isFalse);

        release.complete();
        await activeUse;

        expect(runtime.isDisposed, isTrue);
      } finally {
        await owner.dispose();
        await StorageService.resetForTesting();
        await directory.delete(recursive: true);
      }
    },
  );
}
