// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/platform/ios_storage_execution_guard.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('peerlink/mutation_background_task');
  final messenger = binding.defaultBinaryMessenger;
  late Set<String> active;
  late List<String> calls;
  late bool allowed;

  setUp(() {
    active = {};
    calls = [];
    allowed = true;
    IosStorageExecutionGuard.enableRunnerBridge();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final token = (call.arguments as Map)['token'] as String;
      return switch (call.method) {
        'begin' => allowed && active.add(token),
        'validate' => active.contains(token),
        'end' => active.remove(token),
        _ => throw MissingPluginException(),
      };
    });
  });
  tearDown(() {
    IosStorageExecutionGuard.disableRunnerBridgeForTesting();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'one lease covers overlapping reads and releases after both scopes',
    () async {
      final first = await IosStorageExecutionGuard.acquire();
      final second = await IosStorageExecutionGuard.acquire();
      expect(calls, ['begin', 'validate']);
      await first.release();
      expect(active, hasLength(1));
      await second.release();
      expect(calls, ['begin', 'validate', 'end']);
      expect(active, isEmpty);
    },
  );

  test(
    'expiration fences new admission while an existing scope unwinds',
    () async {
      final first = await IosStorageExecutionGuard.acquire();
      final token = active.single;
      active.clear();
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('expired', token),
        ),
        (_) {},
      );
      final expired = isA<StorageExecutionDenied>().having(
        (error) => error.diagnosticReason,
        'reason',
        DiagnosticReason.storageExecutionExpired,
      );
      expect(first.check, throwsA(expired));
      await expectLater(IosStorageExecutionGuard.acquire(), throwsA(expired));
      await first.release();
      final resumed = await IosStorageExecutionGuard.acquire();
      expect(active.single, isNot(token));
      await resumed.release();
    },
  );

  test(
    'a mutation queued before suspension does not start after denied admission',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'peerlink-storage-execution',
      );
      await ApplicationPersistence.initialize(directory: dir);
      addTearDown(() async {
        await ApplicationPersistence.close(directory: dir);
        await dir.delete(recursive: true);
      });
      final entered = Completer<void>();
      final finish = Completer<void>();
      final running = ApplicationPersistence.withMutationLock(
        'fixture',
        () async {
          entered.complete();
          await finish.future;
        },
      );
      await entered.future;
      final queued = ApplicationPersistence.withMutationLock(
        'fixture',
        () async => fail('mutation started without UIKit lease'),
      );
      final rejected = expectLater(
        queued,
        throwsA(isA<StorageExecutionDenied>()),
      );
      allowed = false;
      finish.complete();
      await running;
      await rejected;
      expect(ApplicationPersistence.activeWriterLeaseCount, 0);
      expect(active, isEmpty);
      allowed = true;
      await ApplicationPersistence.withMutationLock('fixture', () async {});
    },
  );
}
