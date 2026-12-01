import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/profile/infrastructure/local_avatar_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late StorageService storage;
  late LocalAvatarCache cache;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('peerlink-local-avatar-');
    storage = StorageService(rootDirectoryResolver: () async => root);
    await storage.init();
    cache = LocalAvatarCache(storage: storage);
  });

  tearDown(() async {
    await StorageService.resetForTesting();
    await root.delete(recursive: true);
  });

  test('returns an existing local avatar path without recovery', () async {
    final path = await storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: 'peer-a_1',
      fileName: 'avatar_peer-a.png',
      bytes: <int>[1, 2, 3],
    );
    await storage.getSettings().put(LocalAvatarCache.settingsKey, {
      'peer-a': {'path': path, 'updatedAtMs': 1},
    });

    expect(cache.validPathForPeer('peer-a'), path);
    expect(await cache.restorePathForPeer('peer-a'), path);
  });

  test('restores missing path from embedded bytes and persists it', () async {
    await storage.getSettings().put(LocalAvatarCache.settingsKey, {
      'peer-a': {
        'path': '${root.path}/missing.png',
        'updatedAtMs': 42,
        'mimeType': 'image/png',
        'embeddedBytesBase64': base64Encode(<int>[137, 80, 78, 71]),
      },
    });

    final restored = await cache.restorePathForPeer('peer-a');

    expect(restored, isNotNull);
    expect(File(restored!).existsSync(), isTrue);
    final persisted =
        storage.getSettings().get(LocalAvatarCache.settingsKey) as Map;
    expect(
      (persisted['peer-a'] as Map)['path'],
      storage.mediaPaths.encode(restored),
    );
  });

  test(
    'legacy relocated avatar is available without embedded or network recovery',
    () async {
      final path = await storage.saveMediaBytes(
        peerId: '_avatars',
        messageId: 'peer-a_1',
        fileName: 'avatar_peer-a.png',
        bytes: [1],
      );
      await storage.getSettings().put(LocalAvatarCache.settingsKey, {
        'peer-a': {
          'path': '/old-container/media/_avatars/peer-a_1-avatar_peer-a.png',
          'updatedAtMs': 1,
        },
      });
      expect(cache.validPathForPeer('peer-a'), path);
      expect(await cache.restorePathForPeer('peer-a'), path);
    },
  );

  test('durable avatar locator resolves using the current root', () async {
    final path = await storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: 'peer-a_1',
      fileName: 'avatar_peer-a.png',
      bytes: [1],
    );
    await storage.getSettings().put(LocalAvatarCache.settingsKey, {
      'peer-a': {'path': storage.mediaPaths.encode(path), 'updatedAtMs': 1},
    });
    expect(cache.validPathForPeer('peer-a'), path);
  });

  test('invalid embedded bytes leave the avatar unavailable', () async {
    await storage.getSettings().put(LocalAvatarCache.settingsKey, {
      'peer-a': {'embeddedBytesBase64': 'not-base64'},
    });

    expect(await cache.restorePathForPeer('peer-a'), isNull);
    expect(cache.validPathForPeer('peer-a'), isNull);
  });

  test('local cache has no network runtime dependency', () {
    final source = File(
      'lib/features/profile/infrastructure/local_avatar_cache.dart',
    ).readAsStringSync();

    expect(source, isNot(contains('NodeFacade')));
    expect(source, isNot(contains('ProfileTransport')));
    expect(source, isNot(contains('NetworkDependencies')));
  });
}
