// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/media_path_codec.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/media/infrastructure/canonical_media_store.dart';
import 'package:peerlink/features/media/infrastructure/encrypted_media_format.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:peerlink/features/profile/application/avatar_service.dart';
import 'package:peerlink/features/profile/application/profile_transport.dart';
import 'package:peerlink/features/contacts/application/contact_profile_api.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'dart:typed_data';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/application/chat_group_service.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _AvatarTransport extends Fake implements ProfileTransport {
  @override
  String get peerId => 'local-avatar-test';
}

class _AvatarContacts extends Fake implements ContactProfileApi {}

class _GroupRuntime extends Fake implements ChatRuntimeApi {}

class _GroupFlow extends Fake implements ChatGroupFlowService {}

class _DeleteFailure extends Fake implements File {
  _DeleteFailure(this.file);
  final File file;
  bool fail = true;
  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<int> length() => file.length();
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      file.open(mode: mode);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (fail) throw const FileSystemException('synthetic unlink failure');
    return file.delete(recursive: recursive);
  }
}

void main() {
  late Directory root;
  late _Secrets secrets;
  late StorageService storage;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('canonical-media-test-');
    secrets = _Secrets();
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
  });
  tearDown(() async {
    await storage.dispose();
    await root.delete(recursive: true);
  });

  test(
    'authenticated bounded RAM read creates no plaintext file and rejects corruption/limits',
    () async {
      await storage.init();
      final bytes = Uint8List.fromList(
        List.generate(3 * 1024 * 1024, (i) => i % 251),
      );
      final path = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'm',
        fileName: 'clip.mp4',
        bytes: bytes,
      );
      Future<Set<String>> inventory() async =>
          (await root
                  .list(recursive: true)
                  .where((e) => e is File)
                  .map((e) => e.path)
                  .toList())
              .toSet();
      final before = await inventory();
      expect(await storage.readMediaBytes(path, bytes.length), bytes);
      expect(await inventory(), before);
      await expectLater(
        storage.readMediaBytes(path, bytes.length - 1),
        throwsStateError,
      );
      final file = File(path);
      final encrypted = await file.readAsBytes();
      encrypted[encrypted.length - 1] ^= 1;
      await file.writeAsBytes(encrypted, flush: true);
      // Repeating an already committed attachment only looks up its locator.
      expect(
        await storage.saveMediaFile(
          peerId: 'peer',
          messageId: 'm',
          fileName: 'clip.mp4',
          sourcePath: path,
        ),
        path,
      );
      // Consuming bytes still authenticates every tag before returning anything.
      await expectLater(
        storage.readMediaBytes(path, bytes.length),
        throwsA(anything),
      );
      expect(await inventory(), before);
    },
  );

  test(
    'large receive stage writes yield and preserve authenticated bytes',
    () async {
      await storage.init();
      final bytes = Uint8List(12 * 1024 * 1024)..[0] = 42;
      var ticks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => ticks++,
      );
      try {
        final path = await storage.saveMediaBytes(
          peerId: 'peer',
          messageId: 'incoming',
          fileName: 'clip.mp4',
          bytes: bytes,
        );
        expect(await storage.readMediaBytes(path, bytes.length), bytes);
        expect(ticks, greaterThan(0));
      } finally {
        timer.cancel();
      }
    },
  );

  test(
    'canonical video handoff reuses object without plaintext presentation; corrupt input denies',
    () async {
      await storage.init();
      final path = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'picked',
        fileName: 'clip.mp4',
        bytes: Uint8List.fromList(List.generate(256 * 1024, (i) => i % 251)),
      );
      final objects = Directory('${root.path}/media/objects');
      final before = await objects
          .list(recursive: true)
          .where((e) => e is File)
          .length;
      final saved = await storage.saveMediaFile(
        peerId: 'peer',
        messageId: 'outgoing',
        fileName: 'clip.mp4',
        sourcePath: path,
      );
      expect(saved, path);
      expect(
        await objects.list(recursive: true).where((e) => e is File).length,
        before,
      );
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      try {
        CanonicalDatabase.configure(
          db,
          secrets.values[CanonicalDatabase.keyName]!,
        );
        expect(
          db
              .select(
                "SELECT count(*) n FROM media_references WHERE attachment IN ('picked','outgoing')",
              )
              .single['n'],
          2,
        );
      } finally {
        db.close();
      }
      final file = File(path);
      final bytes = await file.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      await expectLater(
        storage.saveMediaFile(
          peerId: 'peer',
          messageId: 'bad',
          fileName: 'clip.mp4',
          sourcePath: path,
        ),
        throwsA(anything),
      );
      expect(await file.exists(), true);
    },
  );

  test(
    'restart preserves legacy unknown plaintext and recent leases',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'media-restart-runtime-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final base = Directory('${temporary.path}/peerlink-media-v1');
      final stale = File('${base.path}/runtime-interrupted/.lease');
      stale.parent.createSync(recursive: true);
      stale.writeAsStringSync('active');
      File('${stale.parent.path}/abandoned.stage').writeAsBytesSync([1, 2, 3]);
      stale.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      final recent = File('${base.path}/runtime-live/.lease');
      recent.parent.createSync(recursive: true);
      recent.writeAsStringSync('active');
      final active = File('${recent.parent.path}/active.m4a')
        ..writeAsBytesSync([4, 5, 6]);
      await IOOverrides.runZoned(() async {
        await storage.init();
        expect(await stale.parent.exists(), isTrue);
        expect(
          await File('${stale.parent.path}/abandoned.stage').readAsBytes(),
          [1, 2, 3],
        );
        expect(await active.readAsBytes(), [4, 5, 6]);
        await storage.dispose();
        expect(await active.readAsBytes(), [4, 5, 6]);
      }, getSystemTempDirectory: () => temporary);
    },
  );

  test(
    'last scoped consumer removes only validated presentation copy',
    () async {
      await storage.init();
      final canonical = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'shared',
        fileName: 'clip.mp4',
        bytes: [1, 2, 3],
      );
      final leases = await Future.wait([
        storage.acquireMedia(canonical),
        storage.acquireMedia(canonical),
      ]);
      final first = leases[0]!;
      final second = leases[1]!;
      expect(first.path, second.path);
      await first.release();
      await first.release();
      expect(await File(second.path).readAsBytes(), [1, 2, 3]);
      await second.release();
      expect(await File(second.path).exists(), isFalse);
      expect(await File(canonical).exists(), isTrue);
      final reopened = (await storage.acquireMedia(canonical))!;
      final releasing = reopened.release();
      final racing = storage.acquireMedia(canonical);
      await releasing;
      final last = (await racing)!;
      expect(await File(last.path).readAsBytes(), [1, 2, 3]);
      await last.release();
      expect(await File(last.path).exists(), isFalse);
    },
  );

  test('unscoped API keeps TTL compatibility with scoped consumers', () async {
    await storage.init();
    final canonical = await storage.saveMediaBytes(
      peerId: 'peer',
      messageId: 'legacy',
      fileName: 'clip.mp4',
      bytes: [1, 2, 3],
    );
    final path = (await storage.openMedia(canonical))!;
    final scoped = (await storage.acquireMedia(canonical))!;
    await scoped.release();
    expect(await File(path).readAsBytes(), [1, 2, 3]);
  });

  test(
    'nested player pin survives parent release and retries failed unlink',
    () async {
      await storage.init();
      final canonical = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'nested',
        fileName: 'clip.mp4',
        bytes: [1, 2, 3],
      );
      final parent = (await storage.acquireMedia(canonical))!;
      final player = (await storage.acquireMedia(parent.path))!;
      await parent.release();
      expect(await File(player.path).readAsBytes(), [1, 2, 3]);
      final failure = _DeleteFailure(File(player.path));
      final outerZone = Zone.current;
      await IOOverrides.runZoned(
        () async {
          for (var attempt = 0; attempt < 4; attempt++) {
            await expectLater(
              player.release(),
              throwsA(isA<FileSystemException>()),
            );
          }
          expect(await failure.file.exists(), isTrue);
          // A retry must not unpin another consumer a second time.
          final other = (await storage.acquireMedia(canonical))!;
          failure.fail = false;
          await player.release();
          expect(await failure.file.exists(), isTrue);
          await other.release();
          expect(await failure.file.exists(), isFalse);
        },
        createFile: (path) =>
            path == player.path ? failure : outerZone.run(() => File(path)),
      );
    },
  );

  test(
    'OS lock preserves expired active runtime; process exit allows verified recovery',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'media-lock-restart-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      await IOOverrides.runZoned(() async {
        await storage.init();
        final canonical = await storage.saveMediaBytes(
          peerId: 'peer',
          messageId: 'locked',
          fileName: 'clip.mp4',
          bytes: [1, 2, 3],
        );
        final lease = (await storage.acquireMedia(canonical))!;
        final directory = Directory(
          '${File(lease.path).parent.parent.path}/runtime-locked',
        )..createSync();
        final copy = File(
          '${directory.path}/${File(lease.path).uri.pathSegments.last}',
        )..writeAsBytesSync([1, 2, 3]);
        final holder = await Process.start('dart', [
          'test/fixtures/media_runtime_lock_holder.dart',
          '${directory.path}/.lease',
        ]);
        addTearDown(() {
          holder.kill();
        });
        expect(
          await holder.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 20)),
          'locked',
        );
        // An iOS v2 owner keeps no advisory lock. Its PID alone must prevent
        // recovery until the OS confirms exit, including across suspension.
        final darwinCopy = File(
          '${directory.parent.path}/runtime-ios-v2/${copy.uri.pathSegments.last}',
        );
        if (Platform.isMacOS) {
          await darwinCopy.parent.create();
          await copy.copy(darwinCopy.path);
          final marker = File('${darwinCopy.parent.path}/.lease');
          await marker.writeAsString(
            jsonEncode({'version': 2, 'pid': holder.pid}),
          );
          await marker.setLastModified(
            DateTime.now().subtract(const Duration(hours: 1)),
          );
        }
        await lease.release();
        await storage.dispose();
        await storage.init();
        expect(await copy.readAsBytes(), [1, 2, 3]);
        if (Platform.isMacOS) expect(await darwinCopy.exists(), isTrue);
        await holder.stdin.close();
        expect(await holder.exitCode, 0);
        await storage.dispose();
        await storage.init();
        expect(await copy.exists(), isFalse);
        if (Platform.isMacOS) expect(await darwinCopy.exists(), isFalse);
      }, getSystemTempDirectory: () => temporary);
    },
  );

  for (final failure in ['corrupt', 'missing', 'changed-plaintext']) {
    test(
      'release preserves plaintext without canonical proof: $failure',
      () async {
        await storage.init();
        final canonical = await storage.saveMediaBytes(
          peerId: 'peer',
          messageId: 'proof',
          fileName: 'clip.mp4',
          bytes: [1, 2, 3],
        );
        final ciphertext = await File(canonical).readAsBytes();
        final lease = (await storage.acquireMedia(canonical))!;
        if (failure == 'corrupt') {
          final broken = List<int>.from(ciphertext);
          broken[30] ^= 1;
          await File(canonical).writeAsBytes(broken, flush: true);
        } else if (failure == 'missing') {
          await File(canonical).delete();
        } else {
          await File(lease.path).writeAsBytes([9, 8, 7], flush: true);
        }
        await expectLater(lease.release(), throwsA(anything));
        expect(await File(lease.path).exists(), isTrue);
        await File(canonical).writeAsBytes(ciphertext, flush: true);
        await File(lease.path).writeAsBytes([1, 2, 3], flush: true);
        await lease.release();
        expect(await File(lease.path).exists(), isFalse);
      },
    );
  }

  test(
    'stale recovery validates copies and preserves sole sources and active runtimes',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'media-proven-restart-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      await IOOverrides.runZoned(() async {
        await storage.init();
        final canonical = await storage.saveMediaBytes(
          peerId: 'peer',
          messageId: 'restart',
          fileName: 'clip.mp4',
          bytes: [1, 2, 3],
        );
        final presentation = (await storage.acquireMedia(canonical))!;
        final name = File(presentation.path).uri.pathSegments.last;
        final base = File(presentation.path).parent.parent;
        final stale = Directory('${base.path}/runtime-interrupted')
          ..createSync();
        final verified = File('${stale.path}/$name')
          ..writeAsBytesSync([1, 2, 3]);
        final capture = File('${stale.path}/sole-capture.m4a')
          ..writeAsBytesSync([4, 5, 6]);
        final stage = File('${stale.path}/unknown.stage')
          ..writeAsBytesSync([7]);
        void marker(Directory dir, int owner, bool old) {
          final file = File('${dir.path}/.lease')
            ..writeAsStringSync(jsonEncode({'version': 1, 'pid': owner}));
          if (old) {
            file.setLastModifiedSync(
              DateTime.now().subtract(const Duration(hours: 1)),
            );
          }
        }

        marker(stale, -1, true);
        final active = Directory('${base.path}/runtime-active')..createSync();
        final activeCopy = File('${active.path}/$name')
          ..writeAsBytesSync([1, 2, 3]);
        marker(active, pid, true);
        final recent = Directory('${base.path}/runtime-recent')..createSync();
        final recentCopy = File('${recent.path}/$name')
          ..writeAsBytesSync([1, 2, 3]);
        marker(recent, -1, false);
        final changed = Directory('${base.path}/runtime-changed')..createSync();
        final changedCopy = File('${changed.path}/$name')
          ..writeAsBytesSync([9, 8, 7]);
        marker(changed, -1, true);
        await presentation.release();
        await storage.dispose();
        await storage.init();
        expect(await verified.exists(), isFalse);
        expect(await capture.readAsBytes(), [4, 5, 6]);
        expect(await stage.readAsBytes(), [7]);
        expect(await activeCopy.exists(), isTrue);
        expect(await recentCopy.exists(), isTrue);
        expect(await changedCopy.readAsBytes(), [9, 8, 7]);
        expect(await File(canonical).exists(), isTrue);
      }, getSystemTempDirectory: () => temporary);
    },
  );

  test(
    'shutdown waits for writable creation and byte staging cleanup',
    () async {
      await storage.init();
      final stable = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'stable',
        fileName: 'private.bin',
        bytes: [1, 2, 3],
      );
      final stableCiphertext = await File(stable).readAsBytes();
      final writable = storage.createWritableMedia(extension: '.m4a');
      final saving = storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'racing',
        fileName: 'private.mov',
        bytes: List.filled(1024 * 1024, 7),
      );
      // An accepted stage may fail closed once shutdown starts. Attach the
      // consumer before dispose; a failed save must never leave plaintext.
      final observed = saving.then<Object?>(
        (path) => path,
        onError: (Object error) => error,
      );
      await storage.dispose();
      final lease = await writable;
      final outcome = await observed;
      expect(outcome, anyOf(isA<String>(), isA<StateError>()));
      // Empty writable files remain consumer-owned until explicit release.
      expect(await File(lease.path).length(), 0);
      expect(await File(stable).readAsBytes(), stableCiphertext);
      await lease.release();
      await storage.init();
      expect(await File((await storage.openMedia(stable))!).readAsBytes(), [
        1,
        2,
        3,
      ]);
    },
  );

  test(
    'failed in-flight decrypt cannot skip plaintext shutdown cleanup',
    () async {
      await storage.init();
      final path = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'corrupt',
        fileName: 'private.bin',
        bytes: List.filled(1024 * 1024, 9),
      );
      final lease = await storage.createWritableMedia(extension: '.m4a');
      await File(lease.path).writeAsBytes([4, 5, 6]);
      final encrypted = await File(path).readAsBytes();
      encrypted[30] ^= 1;
      await File(path).writeAsBytes(encrypted, flush: true);
      final opening = storage.openMedia(path);
      final rejected = expectLater(opening, throwsA(anything));
      await storage.dispose();
      await rejected;
      expect(await File(lease.path).readAsBytes(), [4, 5, 6]);
      await lease.release();
      // Cleanup never deletes a damaged canonical object to make a test pass.
      expect(await File(path).readAsBytes(), encrypted);
    },
  );

  test(
    'opaque authenticated objects; on-demand temporary; restart/headless',
    () async {
      await storage.init();
      final content = utf8.encode('private-attachment-plaintext');
      final path = await storage.saveMediaBytes(
        peerId: 'secret-peer',
        messageId: 'secret-message',
        fileName: 'private.jpg',
        bytes: content,
      );
      expect(path, matches(r'/media/objects/[a-f0-9]{2}/[a-f0-9]{32}\.plm$'));
      expect(path, isNot(contains('secret-peer')));
      expect(
        await File(path).readAsBytes(),
        isNot(containsAllInOrder(content)),
      );
      final locator = storage.mediaPaths.encode(path)!;
      expect(locator, startsWith('media:v2:'));
      final plain = (await storage.openMedia(path))!;
      expect(await File(plain).readAsBytes(), content);
      expect(await storage.openMedia(path), plain);
      await storage.dispose();
      expect(await File(plain).exists(), isFalse);
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.initLightweight();
      expect(
        await File(
          (await storage.openMedia(storage.mediaPaths.resolve(locator)))!,
        ).readAsBytes(),
        content,
      );
    },
  );

  test(
    'streaming > multiple chunks; corruption, reordering, truncation and ID binding',
    () async {
      await storage.init();
      final source = File('${root.path}/external-video.mov');
      final bytes = List.generate(
        EncryptedMediaFormat.chunkSize * 3 + 37,
        (i) => i % 251,
      );
      await source.writeAsBytes(bytes);
      final path = await storage.saveMediaFile(
        peerId: 'peer',
        messageId: 'video',
        fileName: 'movie.mov',
        sourcePath: source.path,
      );
      expect(await source.exists(), isTrue);
      final encrypted = await File(path).readAsBytes();
      final id = path.split('/').last.split('.').first;
      final key = base64Decode(secrets.values[CanonicalMediaStore.keyName]!);
      final mutated = File('${root.path}/mutated');
      Future<void> rejected(List<int> bytes, {String? otherId}) async {
        await mutated.writeAsBytes(bytes);
        await expectLater(
          EncryptedMediaFormat.decrypt(
            source: mutated.path,
            objectId: otherId ?? id,
            key: key,
          ),
          throwsA(anything),
        );
      }

      await rejected(encrypted.sublist(0, encrypted.length - 1));
      await rejected([...encrypted, 0]);
      final tampered = List<int>.from(encrypted)..[30] ^= 1;
      await rejected(tampered);
      final swapped = List<int>.from(encrypted);
      final n = EncryptedMediaFormat.chunkSize + 16;
      swapped.setRange(28, 28 + n, encrypted.sublist(28 + n, 28 + n * 2));
      swapped.setRange(28 + n, 28 + n * 2, encrypted.sublist(28, 28 + n));
      await rejected(swapped);
      await rejected(encrypted, otherId: EncryptedMediaFormat.randomId());
      expect(await File((await storage.openMedia(path))!).readAsBytes(), bytes);
    },
  );

  test(
    'gallery presentation retains image suffix and bytes after restart',
    () async {
      await storage.init();
      final paths = <String, List<int>>{};
      for (final extension in [
        'jpg',
        'jpeg',
        'png',
        'gif',
        'webp',
        'heic',
        'heif',
        'bmp',
      ]) {
        final bytes = utf8.encode('image fixture $extension');
        final path = await storage.saveMediaBytes(
          peerId: 'gallery',
          messageId: extension,
          fileName: 'private-name.${extension.toUpperCase()}',
          bytes: bytes,
        );
        paths[storage.mediaPaths.encode(path)!] = bytes;
        final lease = (await storage.acquireMedia(path))!;
        expect(lease.path, endsWith('.$extension'));
        expect(lease.path, isNot(contains('private-name')));
        expect(await File(lease.path).readAsBytes(), bytes);
        await lease.release();
      }
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.initLightweight();
      for (final entry in paths.entries) {
        final lease = (await storage.acquireMedia(
          storage.mediaPaths.resolve(entry.key),
        ))!;
        expect(lease.path, isNot(endsWith('.bin')));
        expect(await File(lease.path).readAsBytes(), entry.value);
        await lease.release();
      }
    },
  );

  test(
    'legacy attachment/avatar/thumbnail references promote before plaintext deletion',
    () async {
      // Fixture creates the old chat/schema + plaintext media layout.
      await storage.initForTesting(rootDirectory: root);
      final attachment = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'm',
        fileName: 'photo.jpg',
        bytes: [1, 2, 3],
      );
      final thumbnail = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 't',
        fileName: 'thumb.jpg',
        bytes: [4, 5],
      );
      final avatar = await storage.saveMediaBytes(
        peerId: '_avatars',
        messageId: 'a',
        fileName: 'avatar.png',
        bytes: [6, 7],
      );
      await storage.getSettings().put(
        'local_avatar_path_v1',
        storage.mediaPaths.encode(avatar),
      );
      final oldDb = sqlite3.open('${root.path}/sqlite/peerlink_chat.sqlite');
      oldDb.execute(
        'INSERT INTO chat_messages (message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
        [
          'm',
          'peer',
          1,
          jsonEncode({
            'localFilePath': storage.mediaPaths.encode(attachment),
            'thumbnailPath': storage.mediaPaths.encode(thumbnail),
          }),
        ],
      );
      oldDb.close();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      for (final source in [attachment, thumbnail, avatar]) {
        expect(await File(source).exists(), isFalse);
      }
      final db = sqlite3.open('${root.path}/database/peerlink.sqlite');
      CanonicalDatabase.configure(
        db,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      final payload =
          jsonDecode(
                db
                        .select('SELECT payload_json FROM chat_messages')
                        .first['payload_json']
                    as String,
              )
              as Map;
      expect(payload['localFilePath'], startsWith('media:v2:'));
      expect(payload['thumbnailPath'], startsWith('media:v2:'));
      db.close();
      expect(
        storage.getSettings().get('local_avatar_path_v1'),
        startsWith('media:v2:'),
      );
      final open = await storage.openMedia(
        storage.mediaPaths.resolve(payload['localFilePath'] as String),
      );
      expect(await File(open!).readAsBytes(), [1, 2, 3]);
    },
  );

  test(
    'legacy embedded avatar backups become objects and leave no durable bytes in state',
    () async {
      await storage.initForTesting(rootDirectory: root);
      await storage.getSettings().put(
        'local_avatar_bytes_b64_v1',
        base64Encode([8, 9, 10]),
      );
      await storage.getSettings().put('peer_avatars_v1', {
        'other': {
          'embeddedBytesBase64': base64Encode([4, 3, 2]),
          'updatedAtMs': 1,
        },
      });
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(storage.getSettings().get('local_avatar_bytes_b64_v1'), isNull);
      final local = storage.getSettings().get('local_avatar_path_v1') as String;
      expect(local, startsWith('media:v2:'));
      expect(
        await File(
          (await storage.openMedia(storage.mediaPaths.resolve(local)))!,
        ).readAsBytes(),
        [8, 9, 10],
      );
      final peer =
          (storage.getSettings().get('peer_avatars_v1') as Map)['other'] as Map;
      expect(peer.containsKey('embeddedBytesBase64'), isFalse);
      expect(peer['path'], startsWith('media:v2:'));
      expect(
        await File(
          (await storage.openMedia(
            storage.mediaPaths.resolve(peer['path'] as String),
          ))!,
        ).readAsBytes(),
        [4, 3, 2],
      );
    },
  );

  test(
    'legacy 64 KiB encrypted objects remain readable after chunk tuning',
    () async {
      await storage.init();
      final source = File('${root.path}/legacy-format-source');
      final bytes = List.generate(
        EncryptedMediaFormat.legacyChunkSize * 2 + 9,
        (i) => i % 251,
      );
      await source.writeAsBytes(bytes);
      final object = await storage.saveMediaFile(
        peerId: 'peer',
        messageId: 'm',
        fileName: 'x',
        sourcePath: source.path,
      );
      final id = object.split('/').last.split('.').first;
      await EncryptedMediaFormat.encrypt(
        source: source.path,
        destination: object,
        objectId: id,
        key: base64Decode(secrets.values[CanonicalMediaStore.keyName]!),
        chunkBytes: EncryptedMediaFormat.legacyChunkSize,
      );
      expect(
        await File((await storage.openMedia(object))!).readAsBytes(),
        bytes,
      );
    },
  );

  test(
    'invalid inline media and avatar do not block valid neighboring messages',
    () async {
      await storage.initForTesting(rootDirectory: root);
      await storage.getSettings().put(
        'local_avatar_bytes_b64_v1',
        'PRIVATE_CANARY%%%',
      );
      final db = sqlite3.open('${root.path}/sqlite/peerlink_chat.sqlite');
      for (final entry in {
        'bad': 'PRIVATE_CANARY%%%',
        'wrong-type': 42,
        'good': base64Encode([7, 8, 9]),
      }.entries) {
        db.execute(
          'INSERT INTO chat_messages (message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
          [
            entry.key,
            'peer',
            1,
            jsonEncode({
              'id': entry.key,
              'peerId': 'peer',
              'fileName': 'x.jpg',
              'fileDataBase64': entry.value,
            }),
          ],
        );
      }
      db.close();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
      ).context();
      await context.run(storage.init);
      final canonical = sqlite3.open(
        '${root.path}/${CanonicalDatabase.relativePath}',
      );
      CanonicalDatabase.configure(
        canonical,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      final rows = canonical.select(
        'SELECT message_id, payload_json FROM chat_messages',
      );
      expect(rows, hasLength(3));
      for (final row in rows) {
        final payload = jsonDecode(row['payload_json'] as String) as Map;
        expect(payload['fileDataBase64'], isNull);
        if (row['message_id'] == 'good') {
          expect(
            await File(
              (await storage.openMedia(payload['localFilePath'] as String))!,
            ).readAsBytes(),
            [7, 8, 9],
          );
        } else {
          expect(payload['localFilePath'], isNull);
        }
      }
      expect(
        canonical
            .select('SELECT phase FROM canonical_storage_migration')
            .single['phase'],
        'complete',
      );
      canonical.close();
      final skips = lines
          .where((line) => line.startsWith('{'))
          .map((line) => jsonDecode(line) as Map)
          .where((e) => e['reason_code'] == 'migration_record_skipped')
          .toList();
      expect(skips, hasLength(3));
      expect(skips.map((e) => e['operation_id']).toSet(), hasLength(1));
      expect(lines.join(), isNot(contains('PRIVATE_CANARY')));
    },
  );

  test(
    'legacy inline attachment is promoted before removing its backup',
    () async {
      await storage.initForTesting(rootDirectory: root);
      final db = sqlite3.open('${root.path}/sqlite/peerlink_chat.sqlite');
      db.execute(
        'INSERT INTO chat_messages (message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
        [
          'inline',
          'peer',
          1,
          jsonEncode({
            'id': 'inline',
            'peerId': 'peer',
            'fileName': 'x.jpg',
            'fileDataBase64': base64Encode([7, 8, 9]),
          }),
        ],
      );
      db.close();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      final canonical = sqlite3.open('${root.path}/database/peerlink.sqlite');
      CanonicalDatabase.configure(
        canonical,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      final payload =
          jsonDecode(
                canonical
                        .select('SELECT payload_json FROM chat_messages')
                        .single['payload_json']
                    as String,
              )
              as Map;
      canonical.close();
      expect(payload['fileDataBase64'], isNull);
      expect(payload['localFilePath'], startsWith('media:v2:'));
      expect(
        await File(
          (await storage.openMedia(
            storage.mediaPaths.resolve(payload['localFilePath'] as String),
          ))!,
        ).readAsBytes(),
        [7, 8, 9],
      );
    },
  );

  test(
    'media plugin registration preserves transport cryptography provider',
    () {
      final before = Cryptography.instance;
      FlutterCryptography.registerWith();
      expect(identical(before, Cryptography.instance), isTrue);
    },
  );

  test(
    'missing media key never regenerates over existing encrypted objects',
    () async {
      await storage.init();
      await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: 'm',
        fileName: 'x',
        bytes: [],
      );
      await storage.dispose();
      secrets.values.remove(CanonicalMediaStore.keyName);
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await expectLater(storage.init(), throwsStateError);
      expect(secrets.values.containsKey(CanonicalMediaStore.keyName), isFalse);
      await expectLater(
        storage.saveMediaBytes(
          peerId: 'peer',
          messageId: 'failed',
          fileName: 'x',
          bytes: [1],
        ),
        throwsStateError,
      );
    },
  );

  test(
    'avatar metadata failure preserves the previously referenced object',
    () async {
      await storage.init();
      final avatars = AvatarService(
        transport: _AvatarTransport(),
        storage: storage,
        chatSummaryStore: const ChatDatabaseSummaryStore(),
        contacts: _AvatarContacts(),
        restoreCachedAvatar: (_) async => null,
        bootstrapSync: false,
      );
      try {
        await avatars.setLocalAvatar(Uint8List.fromList([1, 2, 3]));
        final previous = avatars.localAvatarPath!;
        final previousLocator = storage.getSettings().get(
          'local_avatar_path_v1',
        );
        final db = sqlite3.open('${root.path}/database/peerlink.sqlite');
        CanonicalDatabase.configure(
          db,
          secrets.values[CanonicalDatabase.keyName]!,
        );
        db.execute(
          "CREATE TRIGGER avatar_metadata_fail BEFORE UPDATE ON application_state_nodes WHEN NEW.box='peerlink.settings' AND NEW.path='[\"local_avatar_path_v1\"]' BEGIN SELECT RAISE(ABORT, 'reserved avatar metadata failure'); END",
        );
        db.close();
        await expectLater(
          avatars.setLocalAvatar(Uint8List.fromList([4, 5, 6])),
          throwsA(isA<SqliteException>()),
        );
        expect(await File(previous).exists(), isTrue);
        expect(avatars.localAvatarPath, previous);
        expect(
          storage.getSettings().get('local_avatar_path_v1'),
          previousLocator,
        );
        expect(await File((await storage.openMedia(previous))!).readAsBytes(), [
          1,
          2,
          3,
        ]);
      } finally {
        await avatars.dispose();
      }
    },
  );

  Database keyedDatabase() {
    final db = sqlite3.open('${root.path}/database/peerlink.sqlite');
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  test(
    'message upserts preserve shared attachments and repeated GC entries',
    () async {
      await storage.init();
      final path = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'm',
        fileName: 'x.jpg',
        bytes: [1, 2, 3],
      );
      final thumbnail = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'm:thumbnail',
        fileName: 'thumb.jpg',
        bytes: [4, 5],
      );
      final db = keyedDatabase();
      try {
        final payload = jsonEncode({
          'localFilePath': storage.mediaPaths.encode(path),
          'thumbnailPath': storage.mediaPaths.encode(thumbnail),
          'fileName': 'x.jpg',
        });
        for (var iteration = 0; iteration < 4; iteration++) {
          for (final peer in ['p', 'group:g']) {
            db.execute(
              '''
            INSERT INTO chat_messages (peer_id, message_id, timestamp_ms, payload_json)
            VALUES (?, 'm', ?, ?)
            ON CONFLICT(peer_id, message_id) DO UPDATE SET
              timestamp_ms=excluded.timestamp_ms, payload_json=excluded.payload_json
          ''',
              [peer, iteration, payload],
            );
          }
        }
        expect(db.select('SELECT * FROM chat_messages'), hasLength(2));
        expect(db.select('SELECT * FROM message_attachments'), hasLength(2));
        expect(db.select('SELECT * FROM media_references'), hasLength(4));
        expect(db.select('SELECT * FROM media_derivations'), hasLength(1));
        db.execute("DELETE FROM chat_messages WHERE peer_id='p'");
      } finally {
        db.close();
      }
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(await File((await storage.openMedia(path))!).readAsBytes(), [
        1,
        2,
        3,
      ]);
      expect(await File((await storage.openMedia(thumbnail))!).readAsBytes(), [
        4,
        5,
      ]);
    },
  );

  for (final savedRevision in [null, 7, '8']) {
    test('embedded local avatar restores revision $savedRevision', () async {
      await storage.init();
      await storage.getSettings().updateAll((box) {
        box['local_avatar_bytes_b64_v1'] = base64Encode([1, 2, 3]);
        box['local_avatar_updated_at_ms_v1'] = 500;
        if (savedRevision != null) {
          box['local_avatar_revision_v1'] = savedRevision;
        }
      });
      final avatars = AvatarService(
        transport: _AvatarTransport(),
        storage: storage,
        chatSummaryStore: const ChatDatabaseSummaryStore(),
        contacts: _AvatarContacts(),
        restoreCachedAvatar: (_) async => null,
        bootstrapSync: false,
      );
      try {
        await avatars.restoreLocalCache();
        final expectedRevision = int.tryParse('$savedRevision') ?? 1;
        expect(
          storage.getSettings().get('local_avatar_revision_v1'),
          expectedRevision,
        );
        expect(
          await File(
            (await storage.openMedia(avatars.localAvatarPath))!,
          ).readAsBytes(),
          [1, 2, 3],
        );
        final db = keyedDatabase();
        try {
          expect(
            db
                .select(
                  'SELECT version FROM avatar_references WHERE owner_kind=\'local_profile\'',
                )
                .single['version'],
            expectedRevision,
          );
        } finally {
          db.close();
        }
      } finally {
        await avatars.dispose();
      }
    });
  }

  void persistAttachment(
    Database db,
    String peer,
    String message,
    String path, {
    String? thumbnail,
  }) {
    db.execute(
      'INSERT INTO chat_messages (peer_id,message_id,timestamp_ms,payload_json) VALUES (?,?,1,?)',
      [
        peer,
        message,
        jsonEncode({
          'localFilePath': storage.mediaPaths.encode(path),
          'thumbnailPath': storage.mediaPaths.encode(thumbnail),
          'fileName': '$message.jpg',
          'mimeType': 'image/jpeg',
        }),
      ],
    );
  }

  test(
    'concurrent cross-chat imports deduplicate content and preserve filenames',
    () async {
      await storage.init();
      final paths = await Future.wait(
        List.generate(
          6,
          (i) => storage.saveMediaBytes(
            peerId: 'peer-$i',
            messageId: 'same-id',
            fileName: '$i.jpg',
            bytes: [1, 2, 3],
          ),
        ),
      );
      expect(paths.toSet(), hasLength(1));
      final db = keyedDatabase();
      try {
        for (var i = 0; i < paths.length; i++) {
          persistAttachment(db, 'peer-$i', 'same-id', paths[i]);
        }
        expect(db.select('SELECT id FROM media_objects'), hasLength(1));
        expect(db.select('SELECT * FROM message_attachments'), hasLength(6));
        expect(
          db.select('SELECT DISTINCT filename FROM media_references'),
          hasLength(1),
        );
        db.execute("DELETE FROM chat_messages WHERE peer_id='peer-0'");
      } finally {
        db.close();
      }
      await storage.deleteMediaFile(
        paths.first,
        peerId: 'peer-0',
        messageId: 'same-id',
      );
      expect(await File(paths.first).exists(), isTrue);
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.initLightweight();
      expect(
        await File((await storage.openMedia(paths.first))!).readAsBytes(),
        [1, 2, 3],
      );
      final reopened = keyedDatabase();
      reopened.execute('DELETE FROM chat_messages');
      reopened.close();
      for (var i = 1; i < 6; i++) {
        await storage.deleteMediaFile(
          paths.first,
          peerId: 'peer-$i',
          messageId: 'same-id',
        );
      }
      expect(await File(paths.first).exists(), isFalse);
    },
  );

  test(
    'different content and size remain independent; corruption never silently reused',
    () async {
      await storage.init();
      final a = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'a',
        fileName: 'same',
        bytes: [1, 2],
      );
      final b = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'b',
        fileName: 'same',
        bytes: [1, 3],
      );
      final c = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'c',
        fileName: 'same',
        bytes: [1, 2, 0],
      );
      expect({a, b, c}, hasLength(3));
      final encrypted = await File(a).readAsBytes();
      encrypted[30] ^= 1;
      await File(a).writeAsBytes(encrypted);
      await expectLater(
        storage.saveMediaBytes(
          peerId: 'p',
          messageId: 'd',
          fileName: 'same',
          bytes: [1, 2],
        ),
        throwsA(anything),
      );
    },
  );

  test('hash plus size candidate still requires byte identity', () async {
    await storage.init();
    final a = await storage.saveMediaBytes(
      peerId: 'p',
      messageId: 'a',
      fileName: 'x',
      bytes: [1, 2],
    );
    final db = keyedDatabase();
    // Forge the lookup digest; the authenticated object's actual digest differs.
    final digest = (await Sha256().hash([
      3,
      4,
    ])).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    db.execute('UPDATE media_objects SET digest=?', [digest]);
    db.close();
    await expectLater(
      storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'b',
        fileName: 'x',
        bytes: [3, 4],
      ),
      throwsStateError,
    );
    expect(await File(a).exists(), isTrue);
  });

  test('avatar and pending references protect an attachment object', () async {
    await storage.init();
    final path = await storage.saveMediaBytes(
      peerId: 'p',
      messageId: 'm',
      fileName: 'x',
      bytes: [9],
    );
    await storage.getSettings().put(
      'local_avatar_path_v1',
      storage.mediaPaths.encode(path),
    );
    await storage.deleteMediaFile(path, peerId: 'p', messageId: 'm');
    expect(await File(path).exists(), isTrue);
    await storage.getSettings().delete('local_avatar_path_v1');
    await storage.deleteMediaFile(path);
    expect(await File(path).exists(), isFalse);
  });

  test(
    'attachment update rollback preserves reference; thumbnails are shared derived objects',
    () async {
      await storage.init();
      final full = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'm',
        fileName: 'x',
        bytes: [1],
      );
      final thumb = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'm:thumbnail',
        fileName: 't',
        bytes: [2],
      );
      await storage.linkMediaThumbnail(full, thumb);
      expect(await storage.findMediaThumbnail(full), thumb);
      final other = await storage.saveMediaFile(
        peerId: 'q',
        messageId: 'n:thumbnail',
        fileName: 't',
        sourcePath: thumb,
      );
      expect(other, thumb);
      final db = keyedDatabase();
      persistAttachment(db, 'p', 'm', full, thumbnail: thumb);
      persistAttachment(db, 'q', 'n', full, thumbnail: thumb);
      db.execute('BEGIN IMMEDIATE');
      db.execute("DELETE FROM chat_messages WHERE peer_id='p'");
      db.execute('ROLLBACK');
      expect(db.select('SELECT * FROM message_attachments'), hasLength(2));
      db.execute("DELETE FROM chat_messages WHERE peer_id='p'");
      db.close();
      await storage.deletePeerMediaDirectory('p');
      expect(await File(full).exists(), isTrue);
      expect(await File(thumb).exists(), isTrue);
    },
  );

  test(
    'foreground consolidates historical encrypted copies and rewrites every reference',
    () async {
      await storage.init();
      final full = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'm',
        fileName: 'x',
        bytes: [1, 2, 3],
      );
      final id = EncryptedMediaFormat.randomId();
      final duplicate = File(
        '${root.path}/media/objects/${id.substring(0, 2)}/$id.plm',
      );
      await duplicate.parent.create(recursive: true);
      final fixtureDirectory = await Directory.systemTemp.createTemp(
        'historical-media-source-',
      );
      addTearDown(() => fixtureDirectory.delete(recursive: true));
      final source = File('${fixtureDirectory.path}/fixture');
      await source.writeAsBytes([1, 2, 3]);
      final digest = await EncryptedMediaFormat.encrypt(
        source: source.path,
        destination: duplicate.path,
        objectId: id,
        key: base64Decode(secrets.values[CanonicalMediaStore.keyName]!),
      );
      final db = keyedDatabase();
      db.execute('INSERT INTO media_objects VALUES (?,?,?,?,?,?,1)', [
        id,
        'q',
        'n',
        'different.jpg',
        3,
        digest,
      ]);
      persistAttachment(db, 'p', 'm', full);
      persistAttachment(db, 'q', 'n', duplicate.path);
      db.execute("UPDATE media_versions SET version=2 WHERE owner='objects'");
      db.execute("UPDATE canonical_storage_migration SET phase='staging'");
      db.close();
      await storage.getSettings().put(
        'local_avatar_path_v1',
        storage.mediaPaths.encode(duplicate.path),
      );
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await expectLater(storage.initLightweight(), throwsStateError);
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      final result = keyedDatabase();
      expect(result.select('SELECT id FROM media_objects'), hasLength(1));
      expect(
        result.select('SELECT DISTINCT media_id FROM message_attachments'),
        hasLength(1),
      );
      final payloads = result.select(
        "SELECT json_extract(payload_json,'\$.localFilePath') AS path FROM chat_messages",
      );
      expect(payloads.map((r) => r['path']).toSet(), hasLength(1));
      final locator = payloads.first['path'] as String;
      result.close();
      expect(storage.getSettings().get('local_avatar_path_v1'), locator);
      expect(await File((await storage.openMedia(locator))!).readAsBytes(), [
        1,
        2,
        3,
      ]);
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'restart resumes GC after ciphertext deletion before metadata commit',
    () async {
      await storage.init();
      final path = await storage.saveMediaBytes(
        peerId: 'p',
        messageId: 'm',
        fileName: 'x',
        bytes: [8],
      );
      final db = keyedDatabase();
      final id = db.select('SELECT id FROM media_objects').single['id'];
      db.execute('DELETE FROM media_references');
      db.execute('INSERT INTO media_gc VALUES (?)', [id]);
      db.close();
      await storage.dispose();
      await File(path).delete();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      final reopened = keyedDatabase();
      expect(reopened.select('SELECT id FROM media_objects'), isEmpty);
      expect(reopened.select('SELECT media_id FROM media_gc'), isEmpty);
      reopened.close();
    },
  );

  test(
    'typed avatar owners share one object, versions rollback and survive headless',
    () async {
      await storage.init();
      final path = await storage.saveMediaBytes(
        peerId: '_avatars',
        messageId: 'peer_7',
        fileName: 'avatar.png',
        bytes: [3, 7],
      );
      final locator = storage.mediaPaths.encode(path);
      await storage.getSettings().updateAll((box) {
        box['local_avatar_path_v1'] = locator;
        box['local_avatar_updated_at_ms_v1'] = 500;
        box['local_avatar_revision_v1'] = 5;
        box['peer_avatars_v1'] = {
          'peer': {'path': locator, 'updatedAtMs': 700, 'revision': 7},
        };
      });
      await storage.getGroupMeta().put('state.v1', {
        'group:one': {
          'avatarPath': locator,
          'avatarUpdatedAtMs': 900,
          'avatarRevision': 9,
        },
        'group:two': {
          'avatarPath': locator,
          'avatarUpdatedAtMs': 1000,
          'avatarRevision': 10,
        },
      });
      final db = keyedDatabase();
      try {
        expect(db.select('SELECT * FROM avatar_references'), hasLength(4));
        expect(
          db.select('SELECT DISTINCT media_id FROM avatar_references'),
          hasLength(1),
        );
        expect(
          db
              .select('SELECT version FROM avatar_references ORDER BY version')
              .map((r) => r['version']),
          [5, 7, 9, 10],
        );
        db.execute('BEGIN IMMEDIATE');
        db.execute(
          "UPDATE application_state_nodes SET value_json='20' WHERE box='peerlink.group_meta' AND path='[\"state.v1\",\"group:one\",\"avatarRevision\"]'",
        );
        expect(
          db
              .select(
                "SELECT version FROM avatar_references WHERE owner_id='group:one'",
              )
              .single['version'],
          20,
        );
        db.execute('ROLLBACK');
        expect(
          db
              .select(
                "SELECT version FROM avatar_references WHERE owner_id='group:one'",
              )
              .single['version'],
          9,
        );
      } finally {
        db.close();
      }
      await storage.getSettings().put('unrelated', 'value');
      await storage.deleteMediaFile(
        path,
        peerId: '_avatars',
        messageId: 'peer_7',
      );
      await storage.getSettings().delete('local_avatar_path_v1');
      await storage.getSettings().delete('peer_avatars_v1');
      await storage.getGroupMeta().update(
        'state.v1',
        (raw) => Map<String, dynamic>.from(raw as Map)..remove('group:one'),
      );
      await storage.deleteMediaFile(path);
      expect(await File(path).exists(), isTrue);
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.initLightweight();
      final reopened = keyedDatabase();
      expect(
        reopened
            .select(
              'SELECT owner_kind, owner_id, version FROM avatar_references',
            )
            .single
            .values,
        ['group', 'group:two', 10],
      );
      reopened.close();
      expect(await File((await storage.openMedia(locator))!).readAsBytes(), [
        3,
        7,
      ]);
      await storage.getGroupMeta().delete('state.v1');
      await storage.deleteMediaFile(path);
      expect(await File(path).exists(), isFalse);
    },
  );

  test(
    'group avatar commit failure restores path/version; stale and concurrent updates are ordered',
    () async {
      await storage.init();
      final summaries = ChatSummaryService(
        summaryStore: const ChatDatabaseSummaryStore(),
        settingsBox: storage.getSettings(),
        groupMetaBox: storage.getGroupMeta(),
        mediaPaths: storage.mediaPaths,
      );
      final groups = ChatGroupService(
        facade: _GroupRuntime(),
        storage: storage,
        groupFlowService: _GroupFlow(),
      );
      final chat = Chat(peerId: 'group:avatar', name: 'Avatar', isGroup: true)
        ..avatarRevision = 1;
      Future<void> update(int version, List<int> bytes) =>
          groups.saveGroupAvatarBytes(
            groupChat: chat,
            bytes: Uint8List.fromList(bytes),
            mimeType: 'image/png',
            updatedAtMs: version,
            persistChatSummary: summaries.persistChatSummary,
          );
      await update(1, [1]);
      final previous = chat.avatarPath;
      final db = keyedDatabase();
      db.execute(
        "CREATE TRIGGER group_avatar_fail BEFORE UPDATE ON application_state_nodes WHEN NEW.box='peerlink.group_meta' AND NEW.path='[\"state.v1\",\"group:avatar\",\"avatarPath\"]' BEGIN SELECT RAISE(ABORT, 'reserved failure'); END",
      );
      db.close();
      await expectLater(update(2, [2]), throwsA(isA<SqliteException>()));
      expect(chat.avatarPath, previous);
      expect(chat.avatarUpdatedAtMs, 1);
      expect(await File(previous!).exists(), isTrue);
      final failed = keyedDatabase();
      expect(
        failed
            .select('SELECT version FROM avatar_references')
            .single['version'],
        1,
      );
      failed.execute('DROP TRIGGER group_avatar_fail');
      failed.close();
      await Future.wait([
        update(4, [4]),
        update(3, [3]),
        update(5, [5]),
      ]);
      expect(chat.avatarUpdatedAtMs, 5);
      expect(
        await File((await storage.openMedia(chat.avatarPath))!).readAsBytes(),
        [5],
      );
      expect(await File(previous).exists(), isFalse);
      final restoredSummary = ChatSummaryService(
        summaryStore: const ChatDatabaseSummaryStore(),
        settingsBox: storage.getSettings(),
        groupMetaBox: storage.getGroupMeta(),
        mediaPaths: storage.mediaPaths,
      )..loadGroupMetaFromSettings();
      final restored = restoredSummary.knownGroupChat(chat.peerId);
      expect(restored?.avatarUpdatedAtMs, 5);
      expect(restored?.avatarPath, chat.avatarPath);
    },
  );

  test(
    'legacy group avatar promotion creates typed ownership after restart',
    () async {
      await storage.initForTesting(rootDirectory: root);
      final legacy = await storage.saveMediaBytes(
        peerId: '_group_avatars',
        messageId: 'group:legacy_12',
        fileName: 'avatar.png',
        bytes: [12],
      );
      await storage.getGroupMeta().put('state.v1', {
        'group:legacy': {
          'avatarPath': storage.mediaPaths.encode(legacy),
          'avatarUpdatedAtMs': 12,
        },
      });
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(await File(legacy).exists(), isFalse);
      final db = keyedDatabase();
      expect(
        db
            .select(
              'SELECT owner_kind, owner_id, version FROM avatar_references',
            )
            .single
            .values,
        ['group', 'group:legacy', 1],
      );
      db.close();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      final meta =
          (storage.getGroupMeta().get('state.v1') as Map)['group:legacy']
              as Map;
      expect(meta['avatarPath'], startsWith('media:v2:'));
      expect(
        await File(
          (await storage.openMedia(meta['avatarPath'] as String))!,
        ).readAsBytes(),
        [12],
      );
    },
  );

  test(
    'schema 3 avatar metadata requires foreground readiness 4 promotion',
    () async {
      await storage.init();
      final path = await storage.saveMediaBytes(
        peerId: '_avatars',
        messageId: 'p_1',
        fileName: 'a',
        bytes: [1],
      );
      await storage.getSettings().put('peer_avatars_v1', {
        'p': {'path': storage.mediaPaths.encode(path), 'updatedAtMs': 1},
      });
      final db = keyedDatabase();
      db.execute('DELETE FROM avatar_references');
      db.execute("UPDATE media_versions SET version=3 WHERE owner='objects'");
      db.execute("UPDATE canonical_storage_migration SET phase='staging'");
      db.close();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await expectLater(storage.initLightweight(), throwsStateError);
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      final promoted = keyedDatabase();
      expect(
        promoted
            .select(
              'SELECT owner_id, version, object_kind FROM avatar_references',
            )
            .single
            .values,
        ['p', 1, 'user_avatar'],
      );
      expect(
        promoted
            .select("SELECT version FROM media_versions WHERE owner='objects'")
            .single['version'],
        4,
      );
      promoted.close();
      expect(await File((await storage.openMedia(path))!).readAsBytes(), [1]);
    },
  );

  test('unknown historical picker retains encrypted bytes and completes', () async {
    await storage.dispose();
    final container = await Directory.systemTemp.createTemp('picker-recovery-');
    final installedRoot = Directory(
      '${container.path}/Library/Application Support/peerlink',
    );
    await installedRoot.create(recursive: true);
    final picker = Directory('${container.path}/Documents/picked_images');
    await picker.create(recursive: true);
    final original = File('${picker.path}/orphaned-original.jpg');
    final bytes = utf8.encode('picker-recovery-unique-content');
    await original.writeAsBytes(bytes);
    root = installedRoot;
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await storage.init();
    expect(await original.exists(), isFalse);
    final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
    try {
      CanonicalDatabase.configure(
        db,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      expect(
        db
            .select(
              "SELECT count(*) AS n FROM media_references "
              "WHERE owner='_migration_recovery' AND object_kind='recovery_evidence'",
            )
            .single['n'],
        1,
      );
      final id = db
          .select(
            "SELECT media_id FROM media_references WHERE owner='_migration_recovery'",
          )
          .single['media_id'];
      expect(
        await File((await storage.openMedia('media:v2:$id'))!).readAsBytes(),
        bytes,
      );
    } finally {
      db.close();
    }
    await storage.dispose();
    await container.delete(recursive: true);
    root = await Directory.systemTemp.createTemp('canonical-media-test-');
    storage = StorageService(
      secretStore: _Secrets(),
      rootDirectoryResolver: () async => root,
    );
  });

  for (final shared in [false, true]) {
    test('picker exact source survives sandbox rebase (shared=$shared)', () async {
      await storage.dispose();
      final container = await Directory.systemTemp.createTemp('picker-source-');
      final legacyRoot = Directory(
        '${container.path}/Library/Application Support/peerlink',
      );
      await storage.initForTesting(rootDirectory: legacyRoot);
      final picker = Directory('${container.path}/Documents/picked_images');
      await picker.create(recursive: true);
      final original = File('${picker.path}/document.png');
      await original.writeAsBytes([19, 23, 29]);
      await storage.dispose();
      final legacy = sqlite3.open(
        '${legacyRoot.path}/sqlite/peerlink_chat.sqlite',
      );
      legacy.execute(
        'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
        [
          'picked',
          'peer',
          1,
          jsonEncode({
            'id': 'picked',
            'peerId': 'peer',
            'incoming': true,
            'fileName': 'display-name.png',
            'localFilePath':
                '/old-container/Documents/picked_images/document.png',
          }),
        ],
      );
      legacy.close();
      // initForTesting creates today's coordination DB; 3.14.3 source fixtures
      // contain only its historical chat DB and file-backed boxes.
      for (final suffix in ['', '-wal', '-shm']) {
        final coordination = File(
          '${legacyRoot.path}/secure_storage/box_mutations.sqlite$suffix',
        );
        if (await coordination.exists()) await coordination.delete();
      }
      root = shared
          ? Directory(
              '${container.path}/group/Library/Application Support/peerlink',
            )
          : legacyRoot;
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
        legacySourceRoot: shared ? legacyRoot : null,
        legacyHistoricalRoots: shared ? [legacyRoot] : null,
      );
      await storage.init();
      expect(await original.exists(), isFalse);
      final db = keyedDatabase();
      final payload =
          jsonDecode(
                db
                        .select('SELECT payload_json FROM chat_messages')
                        .single['payload_json']
                    as String,
              )
              as Map;
      final locator = payload['localFilePath'] as String;
      expect(locator, startsWith('media:v2:'));
      expect(
        db.select(
          "SELECT 1 FROM media_picker_inventory WHERE state != 'cleaned'",
        ),
        isEmpty,
      );
      db.close();
      expect(await File((await storage.openMedia(locator))!).readAsBytes(), [
        19,
        23,
        29,
      ]);
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(await File((await storage.openMedia(locator))!).readAsBytes(), [
        19,
        23,
        29,
      ]);
      await storage.dispose();
      await container.delete(recursive: true);
      root = await Directory.systemTemp.createTemp('canonical-media-test-');
      storage = StorageService(
        secretStore: _Secrets(),
        rootDirectoryResolver: () async => root,
      );
    });
  }

  test('recovery evidence budget matches the 2 GiB media limit', () {
    expect(CanonicalMediaStore.recoveryEvidenceLimit, 2 * 1024 * 1024 * 1024);
  });

  test(
    'distinct unowned historical picker originals retain separate archives',
    () async {
      await storage.dispose();
      final container = await Directory.systemTemp.createTemp(
        'picker-sequential-',
      );
      root = Directory(
        '${container.path}/Library/Application Support/peerlink',
      );
      await root.create(recursive: true);
      final picker = Directory('${container.path}/Documents/picked_images');
      await picker.create(recursive: true);
      final first = File('${picker.path}/orphan-first.jpg');
      final second = File('${picker.path}/orphan-second.jpg');
      await first.writeAsBytes(utf8.encode('first picker content'));
      await second.writeAsBytes(utf8.encode('different second picker content'));
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(first.existsSync(), isFalse);
      expect(second.existsSync(), isFalse);
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      try {
        CanonicalDatabase.configure(
          db,
          secrets.values[CanonicalDatabase.keyName]!,
        );
        expect(
          db
              .select(
                "SELECT count(DISTINCT media_id) AS n FROM media_references "
                "WHERE owner='_migration_recovery'",
              )
              .single['n'],
          2,
        );
        expect(
          db
              .select(
                "SELECT count(*) AS n FROM media_legacy_sources "
                "WHERE cleaned=0 AND instr(source, '/Documents/picked_images/')>0",
              )
              .single['n'],
          0,
        );
      } finally {
        db.close();
      }
      await storage.dispose();
      await container.delete(recursive: true);
      root = await Directory.systemTemp.createTemp('canonical-media-test-');
      storage = StorageService(
        secretStore: _Secrets(),
        rootDirectoryResolver: () async => root,
      );
    },
  );

  test(
    'duplicate unowned picker originals share one authenticated archive object',
    () async {
      await storage.dispose();
      final container = await Directory.systemTemp.createTemp('picker-dedup-');
      root = Directory(
        '${container.path}/Library/Application Support/peerlink',
      );
      await root.create(recursive: true);
      final picker = Directory('${container.path}/Documents/picked_images');
      await picker.create(recursive: true);
      final bytes = utf8.encode('duplicate-picker-evidence');
      final first = File('${picker.path}/orphan-a.jpg');
      final second = File('${picker.path}/orphan-b.jpg');
      await first.writeAsBytes(bytes);
      await second.writeAsBytes(bytes);
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(await first.exists(), isFalse);
      expect(await second.exists(), isFalse);
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      try {
        CanonicalDatabase.configure(
          db,
          secrets.values[CanonicalDatabase.keyName]!,
        );
        expect(
          db
              .select(
                "SELECT count(DISTINCT media_id) AS n FROM media_references "
                "WHERE owner='_migration_recovery'",
              )
              .single['n'],
          1,
        );
        expect(
          db
              .select(
                "SELECT count(*) AS n FROM media_references "
                "WHERE owner='_migration_recovery'",
              )
              .single['n'],
          2,
        );
      } finally {
        db.close();
      }
      await storage.dispose();
      await container.delete(recursive: true);
      root = await Directory.systemTemp.createTemp('canonical-media-test-');
      storage = StorageService(
        secretStore: _Secrets(),
        rootDirectoryResolver: () async => root,
      );
    },
  );

  test('opaque locators relocate and reject traversal', () {
    const codec = MediaPathCodec('/new/media');
    expect(
      codec.resolve('media:v2:0123456789abcdef0123456789abcdef'),
      '/new/media/objects/01/0123456789abcdef0123456789abcdef.plm',
    );
    expect(() => codec.resolve('media:v2:../x'), throwsFormatException);
  });
}
