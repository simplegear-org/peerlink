import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/headless_message_runtime_owner.dart';
import 'package:peerlink/app/composition/headless_message_runtime.dart';
import 'package:peerlink/core/runtime/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'call-only leases share lightweight storage without creating messaging runtime',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'peerlink-call-only-',
      );
      final storage = StorageService(
        rootDirectoryResolver: () async => directory,
      );
      await storage.init();
      var graphCreations = 0;
      final owner = HeadlessMessageRuntimeOwner(
        storageFactory: () => storage,
        runtimeFactory: (_) async {
          graphCreations++;
          throw StateError('unexpected message runtime');
        },
      );
      try {
        final results = await Future.wait([
          owner.useStorage((s) async => s),
          owner.useStorage((s) async => s),
        ]);
        expect(results.every((s) => identical(s, storage)), isTrue);
        expect(graphCreations, 0);
      } finally {
        await owner.dispose();
        await StorageService.resetForTesting();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'three overlapping callbacks share creation and defer timeout cleanup',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'peerlink-overlap-',
      );
      final storage = StorageService(
        rootDirectoryResolver: () async => directory,
      );
      await storage.init();
      final creationStarted = Completer<void>();
      final releaseCreation = Completer<void>();
      final callbacksStarted = Completer<void>();
      final releaseCallbacks = Completer<void>();
      var creations = 0;
      final observed = <HeadlessMessageRuntime>[];
      final owner = HeadlessMessageRuntimeOwner(
        storageFactory: () => storage,
        runtimeFactory: (storage) async {
          creations += 1;
          creationStarted.complete();
          await releaseCreation.future;
          return HeadlessMessageRuntime.create(storage: storage);
        },
        idleTimeout: const Duration(minutes: 1),
      );
      final callbacks = <Future<void>>[];
      try {
        for (var index = 0; index < 3; index += 1) {
          callbacks.add(
            owner.use((runtime) async {
              observed.add(runtime);
              if (observed.length == 3) callbacksStarted.complete();
              await releaseCallbacks.future;
            }),
          );
        }
        await creationStarted.future;
        expect(creations, 1);
        releaseCreation.complete();
        await callbacksStarted.future;
        expect(
          observed.every((runtime) => identical(runtime, observed.first)),
          true,
        );
        await owner.disposeIfIdle();
        expect(observed.first.isDisposed, false);
        releaseCallbacks.complete();
        await Future.wait(callbacks);
        expect(observed.first.isDisposed, true);
      } finally {
        if (!releaseCreation.isCompleted) releaseCreation.complete();
        if (!releaseCallbacks.isCompleted) releaseCallbacks.complete();
        await Future.wait(callbacks);
        await owner.dispose();
        await StorageService.resetForTesting();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'reuses one minimal runtime for sequential background callbacks',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'peerlink-headless-owner-',
      );
      final storage = StorageService(
        rootDirectoryResolver: () async => directory,
      );
      await storage.init();
      var runtimeCreations = 0;
      final owner = HeadlessMessageRuntimeOwner(
        storageFactory: () => storage,
        runtimeFactory: (storage) async {
          runtimeCreations += 1;
          return HeadlessMessageRuntime.create(storage: storage);
        },
        idleTimeout: const Duration(milliseconds: 10),
      );

      try {
        for (var index = 0; index < 3; index += 1) {
          await owner.use((_) async {});
        }

        expect(runtimeCreations, 1);

        await Future<void>.delayed(const Duration(milliseconds: 30));
        await owner.use((_) async {});

        expect(runtimeCreations, 2);
      } finally {
        await owner.dispose();
        await StorageService.resetForTesting();
        await directory.delete(recursive: true);
      }
    },
  );

  test('disposes every idle runtime before the next background wake', () async {
    final directory = await Directory.systemTemp.createTemp(
      'peerlink-headless-owner-dispose-',
    );
    final storage = StorageService(
      rootDirectoryResolver: () async => directory,
    );
    await storage.init();
    final runtimes = <HeadlessMessageRuntime>[];
    final owner = HeadlessMessageRuntimeOwner(
      storageFactory: () => storage,
      runtimeFactory: (storage) async {
        final runtime = await HeadlessMessageRuntime.create(storage: storage);
        runtimes.add(runtime);
        return runtime;
      },
      idleTimeout: const Duration(milliseconds: 10),
    );

    try {
      for (var index = 0; index < 3; index += 1) {
        await owner.use((_) async {});
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(runtimes[index].isDisposed, isTrue);
      }

      expect(runtimes, hasLength(3));
    } finally {
      await owner.dispose();
      await StorageService.resetForTesting();
      await directory.delete(recursive: true);
    }
  });
}
