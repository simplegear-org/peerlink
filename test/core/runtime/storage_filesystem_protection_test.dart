// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink_storage_protection/peerlink_storage_protection.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.simplegear.peerlink/storage_protection');
  const protection = PeerlinkStorageProtection();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await StorageService.resetForTesting();
  });

  test(
    'foreground repair and headless existing-only requests stay distinct',
    () async {
      final requests = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        requests.add(call);
        return true;
      });
      await protection.prepare(
        path: '/private/root',
        create: false,
        requireExisting: false,
        migrateNativeProjections: true,
      );
      await protection.prepare(
        path: '/private/root',
        create: false,
        requireExisting: true,
      );
      expect(requests.map((call) => call.method), ['prepare', 'prepare']);
      expect(requests.first.arguments, {
        'path': '/private/root',
        'create': false,
        'requireExisting': false,
        'temporary': false,
        'verifyOnly': false,
        'migrateNativeProjections': true,
      });
      expect((requests.last.arguments as Map)['requireExisting'], true);
      expect(
        (requests.last.arguments as Map)['migrateNativeProjections'],
        false,
      );
    },
  );

  test(
    'temporary lease requests cannot be confused with canonical roots',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.arguments, {
          'path': '/private/tmp/peerlink-media-v1',
          'create': true,
          'requireExisting': true,
          'temporary': true,
          'verifyOnly': false,
          'migrateNativeProjections': false,
        });
        return true;
      });
      await protection.prepare(
        path: '/private/tmp/peerlink-media-v1',
        create: true,
        requireExisting: true,
        temporary: true,
      );
    },
  );

  for (final response in [false, null]) {
    test('missing protection confirmation ($response) fails closed', () async {
      messenger.setMockMethodCallHandler(channel, (_) async => response);
      await expectLater(
        protection.prepare(
          path: '/private/root',
          create: false,
          requireExisting: true,
        ),
        throwsStateError,
      );
    });
  }

  test(
    'missing headless plugin never silently bypasses the native gate',
    () async {
      await expectLater(
        protection.prepare(
          path: '/private/root',
          create: false,
          requireExisting: true,
        ),
        throwsA(isA<MissingPluginException>()),
      );
    },
  );

  for (final foreground in [true, false]) {
    test(
      'unavailable platform stops ${foreground ? 'foreground' : 'headless'} before any store write',
      () async {
        final root = await Directory.systemTemp.createTemp('protection-gate-');
        var requests = 0;
        var available = false;
        messenger.setMockMethodCallHandler(channel, (_) async {
          requests++;
          if (!available) throw PlatformException(code: 'storage_unavailable');
          return true;
        });
        final storage = StorageService(
          rootDirectoryResolver: () async {
            await protection.prepare(
              path: root.path,
              create: false,
              requireExisting: !foreground,
            );
            return root;
          },
        );
        try {
          Future<void> open() =>
              foreground ? storage.init() : storage.initLightweight();
          await expectLater(open(), throwsA(isA<PlatformException>()));
          expect(requests, 1);
          expect(await root.list().toList(), isEmpty);
          // After unlock, retry reaches the existing storage owner, rather than
          // caching the failed gate or selecting an empty fallback authority.
          available = true;
          if (foreground) {
            await open();
            expect(await Directory('${root.path}/database').exists(), true);
          } else {
            await expectLater(
              open(),
              throwsStateError,
            ); // No foreground migration yet.
          }
          expect(requests, 2);
        } finally {
          await storage.dispose();
          await root.delete(recursive: true);
        }
      },
    );
  }
}
