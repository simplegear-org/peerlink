import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/media_path_codec.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/features/chat/application/chat_controller_media.dart';
import 'package:peerlink/features/chat/application/chat_media_restore_service.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';

void main() {
  late Directory sandbox;
  late StorageService storage;
  const store = ChatDatabaseChatMessageStore();
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('media_upgrade_');
    storage = StorageService();
    await storage.initForTesting(rootDirectory: Directory('${sandbox.path}/B'));
  });
  tearDown(() async {
    await StorageService.resetForTesting();
    await sandbox.delete(recursive: true);
  });

  Message media(
    String id, {
    String peer = 'peer',
    bool incoming = true,
    String? path,
  }) => Message(
    id: id,
    peerId: peer,
    text: 'photo.jpg',
    fileName: 'photo.jpg',
    kind: MessageKind.file,
    incoming: incoming,
    localFilePath: path,
    transferId: '${peer.startsWith('group:') ? 'grpblob' : 'dirblob'}:$id',
    timestamp: DateTime.utc(2026).add(Duration(seconds: int.tryParse(id) ?? 0)),
  );
  Future<void> process(
    List<Message> messages, {
    StorageService? source,
    void Function()? onPersist,
  }) => ChatControllerMedia.processLoadedMessages(
    storage: source ?? storage,
    peerId: messages.first.peerId,
    stored: messages,
    writeStoredMessages: (id, rows) =>
        store.write(id, rows.map((m) => m.toPersistentJson()).toList()),
    upsertStoredMessages: (id, rows) async {
      onPersist?.call();
      await store.upsert(id, rows.map((m) => m.toPersistentJson()).toList());
    },
    deleteStoredMessagesByIds: store.deleteByIds,
    persistChatSummary: (_) async {},
    deleteManagedMediaForMessage: (_) async {},
  );

  for (final scenario in [('peer', true), ('group:g', true), ('peer', false)]) {
    test(
      'legacy relocation repairs ${scenario.$1} incoming=${scenario.$2}, survives restart',
      () async {
        final path = await storage.saveMediaBytes(
          peerId: scenario.$1,
          messageId: '1',
          fileName: 'photo.jpg',
          bytes: [1, 2, 3],
        );
        final oldPath = path.replaceFirst('/B/', '/A/');
        final rows = [
          media('1', peer: scenario.$1, incoming: scenario.$2, path: oldPath),
        ];
        await process(rows);
        expect(rows.single.localFilePath, path);
        final raw = await ChatDatabaseService.instance
            .customSelect('SELECT payload_json FROM chat_messages')
            .getSingle();
        expect(
          jsonDecode(raw.read<String>('payload_json'))['localFilePath'],
          'media:v1:${scenario.$1}/1-photo.jpg',
        );
        await StorageService.resetForTesting();
        storage = StorageService();
        await storage.initForTesting(
          rootDirectory: Directory('${sandbox.path}/B'),
        );
        final loaded = (await store.read(
          scenario.$1,
        )).map(Message.fromJson).toList();
        var repairs = 0;
        await process(loaded, onPersist: () => repairs++);
        expect(loaded.single.localFilePath, path);
        expect(repairs, 0);
        expect(loaded.single.thumbnailPath, isNull);
      },
    );
  }

  test('prefix recovery ignores thumbnail and incomplete file', () async {
    final path = await storage.saveMediaBytes(
      peerId: 'peer',
      messageId: '1',
      fileName: 'renamed_.png',
      bytes: [1],
    );
    await File(
      '${File(path).parent.path}/1-thumb-first-visible-v2.jpg',
    ).writeAsBytes([4]);
    await File('${File(path).parent.path}/1-incomplete.part').writeAsBytes([5]);
    final rows = [media('1', path: '/old/1-original.jpg')];
    await process(rows);
    expect(rows.single.localFilePath, path);
    await File(path).delete();
    expect(
      await storage.recoverMediaFromLegacy(
        peerId: 'peer',
        messageId: '1',
        fileName: 'photo.jpg',
      ),
      isNull,
    );
  });

  test(
    'older paginated messages are repaired without rewriting initial window',
    () async {
      for (var i = 0; i < 60; i++) {
        final path = await storage.saveMediaBytes(
          peerId: 'peer',
          messageId: '$i',
          fileName: 'photo.jpg',
          bytes: [i],
        );
        await store.upsert('peer', [
          media('$i', path: path.replaceFirst('/B/', '/A/')).toPersistentJson(),
        ]);
      }
      final first = (await store.readPage(
        'peer',
        0,
        50,
      )).map(Message.fromJson).toList();
      final older = (await store.readPage(
        'peer',
        50,
        50,
      )).map(Message.fromJson).toList();
      await process(first);
      await process(older);
      expect(older, hasLength(10));
      expect(await store.count('peer'), 60);
      for (final row in await store.read('peer')) {
        expect(await File(row['localFilePath'] as String).exists(), isTrue);
        expect(row['localFilePath'], contains('/B/media/'));
      }
    },
  );

  test('failed local recovery preserves metadata and writes nothing', () async {
    final message = media('1', path: '/old/source.jpg');
    final rows = [message];
    var writes = 0;
    await expectLater(
      process(
        rows,
        source: _FailingRecoveryStorage(),
        onPersist: () => writes++,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(rows.single, same(message));
    expect(rows.single.localFilePath, '/old/source.jpg');
    expect(writes, 0);
  });

  test(
    'genuine missing incoming file becomes retryable only after local search',
    () async {
      final rows = [media('1', path: '/old/missing.jpg')];
      await process(rows);
      expect(rows.single.localFilePath, isNull);
      expect(
        rows.single.transferStatus,
        RelayMediaTransferService.incomingRetryStatus,
      );
      final outgoing = [media('2', incoming: false, path: '/old/outgoing.jpg')];
      await process(outgoing);
      expect(outgoing.single.localFilePath, '/old/outgoing.jpg');
    },
  );

  for (final peer in ['peer', 'group:g']) {
    test(
      'restore boundary checks local file before download for $peer',
      () async {
        final path = await storage.saveMediaBytes(
          peerId: peer,
          messageId: '1',
          fileName: 'photo.jpg',
          bytes: [1],
        );
        var current = media('1', peer: peer);
        var downloads = 0;
        final retry = RelayMediaRetryCoordinator(
          settingsBox: storage.getSettings(),
        );
        final service = ChatMediaRestoreService(
          relayMediaTransfer: RelayMediaTransferService(),
          relayMediaRetry: retry,
          findMessage: (_, _) async => current,
          replaceMessage: (_, _, transform) async {
            current = transform(current);
          },
          recoverLocalMedia: storage.recoverMediaFromLegacy,
          updateFileProgress:
              (
                _,
                _, {
                required sentBytes,
                required totalBytes,
                required statusText,
              }) async {},
          saveMediaBytes:
              ({
                required peerId,
                required messageId,
                required fileName,
                required bytes,
              }) => storage.saveMediaBytes(
                peerId: peerId,
                messageId: messageId,
                fileName: fileName,
                bytes: bytes,
              ),
          ensureThumbnail: (_) async => null,
          clearProgressUpdate: (_, _) {},
          notifyMessageUpdated: (_) {},
          mediaKeyFor: (peer, id) => '$peer::$id',
          isMessageUpdatesClosed: () => false,
        );
        try {
          final result = await service.restoreMediaFromRelay(
            peerId: peer,
            messageId: '1',
            blobId: 'blob',
            fileName: 'photo.jpg',
            downloadBlob: (_) async {
              downloads++;
              return RelayBlobDownload(
                id: 'blob',
                fileName: 'photo.jpg',
                mimeType: 'image/jpeg',
                sizeBytes: 1,
                payload: Uint8List.fromList([2]),
              );
            },
            restoreInBackground: (_, {required isGroup, force = false}) {},
          );
          expect(result, path);
          expect(current.localFilePath, path);
          expect(downloads, 0);
          expect(retry.attemptsForKey('$peer::1'), 0);
        } finally {
          service.dispose();
          retry.dispose();
        }
      },
    );
  }

  test('existing unmanaged source copy failure preserves old path', () async {
    final old = File('${sandbox.path}/A/media/peer/1-photo.jpg');
    await old.parent.create(recursive: true);
    await old.writeAsBytes([1]);
    await Directory(
      '${sandbox.path}/B/media/peer/1-photo.jpg',
    ).create(recursive: true);
    final rows = [media('1', path: old.path)];
    var writes = 0;
    await expectLater(
      process(rows, onPersist: () => writes++),
      throwsA(isA<FileSystemException>()),
    );
    expect(rows.single.localFilePath, old.path);
    expect(await old.readAsBytes(), [1]);
    expect(writes, 0);
  });

  test(
    'current-root legacy payload lazily converts once, including preview',
    () async {
      final path = await storage.saveMediaBytes(
        peerId: 'peer',
        messageId: '1',
        fileName: 'photo.jpg',
        bytes: [1],
      );
      final json = media('1', path: path).toPersistentJson();
      await ChatDatabaseService.instance.upsertChatSummary('peer', {
        'name': 'peer',
        'lastMessage': json,
      });
      // Seed a row from a pre-locator version without the new write codec.
      await ChatDatabaseService.instance.customStatement(
        'INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json) VALUES (?, ?, ?, ?)',
        ['1', 'peer', 0, jsonEncode(json)],
      );
      final loaded = await store.read('peer');
      expect(loaded.single['localFilePath'], path);
      final raw = await ChatDatabaseService.instance
          .customSelect('SELECT payload_json FROM chat_messages')
          .getSingle();
      final durable = raw.read<String>('payload_json');
      expect(
        jsonDecode(durable)['localFilePath'],
        storage.mediaPaths.encode(path),
      );
      await store.read('peer');
      final again = await ChatDatabaseService.instance
          .customSelect('SELECT payload_json FROM chat_messages')
          .getSingle();
      expect(again.read<String>('payload_json'), durable);
      final preview = await ChatDatabaseService.instance.getChatSummaryAsJson(
        'peer',
      );
      expect((preview!['lastMessage'] as Map)['localFilePath'], path);
    },
  );

  test('locator rebases after physical root move; rejects traversal', () async {
    final path = await storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: 'avatar',
      fileName: 'avatar.png',
      bytes: [7],
    );
    final locator = storage.mediaPaths.encode(path);
    await StorageService.resetForTesting();
    await Directory('${sandbox.path}/B').rename('${sandbox.path}/C');
    storage = StorageService();
    await storage.initForTesting(rootDirectory: Directory('${sandbox.path}/C'));
    final resolved = storage.mediaPaths.resolve(locator)!;
    expect(await File(resolved).readAsBytes(), [7]);
    expect(storage.mediaPaths.resolve(path), resolved);
    expect(
      () => storage.mediaPaths.resolve('${MediaPathCodec.prefix}../escape'),
      throwsFormatException,
    );
    expect(
      () => storage.mediaPaths.encode(
        '${sandbox.path}/C/media/peer/../../escape',
      ),
      throwsFormatException,
    );
  });
}

class _FailingRecoveryStorage extends StorageService {
  @override
  Future<String?> recoverMediaFromLegacy({
    required String peerId,
    required String messageId,
    required String fileName,
    String? previousPath,
    bool allowPickedImageRecovery = false,
    int? expectedSizeBytes,
  }) async {
    throw FileSystemException('Local recovery unavailable');
  }
}
