import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/chat/application/chat_controller_parts.dart';
import 'package:peerlink/features/chat/application/chat_media_restore_service.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/domain/relay_media_retention_policy.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';

void main() {
  final now = DateTime.utc(2026, 10, 7, 12);
  const policy = RelayMediaRetentionPolicy();
  Message media({
    Duration age = const Duration(hours: 25),
    bool incoming = true,
    String peer = 'expiry-peer',
    String? path,
    String name = 'photo.jpg',
    DateTime? receivedAt,
  }) => Message(
    id: 'expiry-message',
    peerId: peer,
    text: name,
    incoming: incoming,
    timestamp: now.subtract(age),
    mediaReceivedAt: receivedAt,
    kind: MessageKind.file,
    fileName: name,
    fileSizeBytes: 3,
    mimeType: 'image/jpeg',
    localFilePath: path,
    transferId:
        '${peer.startsWith('group:') ? 'grpblob' : 'dirblob'}:reference',
    transferStatus: RelayTransferStatus.incomingRelayFetching,
  );

  test('24-hour boundary is inclusive, fresh messages remain eligible', () {
    expect(
      policy.hasExpired(media(age: const Duration(hours: 24)), now: now),
      isTrue,
    );
    expect(
      policy.hasExpired(
        media(age: const Duration(hours: 24) - Duration(seconds: 1)),
        now: now,
      ),
      isFalse,
    );
    expect(
      policy.hasExpired(media(age: const Duration(hours: -1)), now: now),
      isFalse,
    );
  });
  test(
    'incoming local receipt time takes precedence, legacy timestamp remains a fallback',
    () {
      expect(
        policy.hasExpired(
          media(receivedAt: now.subtract(const Duration(hours: 1))),
          now: now,
        ),
        isFalse,
      );
      expect(policy.hasExpired(media(), now: now), isTrue);
      expect(
        policy.hasExpired(media(incoming: false, receivedAt: now), now: now),
        isTrue,
      );
    },
  );
  test('receipt time survives persistence, summary and message mutations', () {
    final original = media(receivedAt: now.subtract(const Duration(hours: 1)));
    final copied = ChatMessageCopy.copy(original, localFilePath: '/media/new');
    expect(copied.mediaReceivedAt, original.mediaReceivedAt);
    expect(
      Message.fromJson(copied.toPersistentJson()).mediaReceivedAt,
      original.mediaReceivedAt,
    );
    expect(
      Message.fromSummaryJson(copied.toSummaryJson()).mediaReceivedAt,
      original.mediaReceivedAt,
    );
    expect(
      policy.hasExpired(
        Message.fromJson(copied.toPersistentJson()),
        now: now.add(const Duration(hours: 23)),
      ),
      isTrue,
    );
  });

  late Directory container;
  late StorageService storage;
  late RelayMediaRetryCoordinator retry;
  late Message current;
  late ChatMediaRestoreService service;
  late int downloads;
  late int writes;
  late int notifications;
  setUp(() async {
    container = await Directory.systemTemp.createTemp('relay_expiry_');
    storage = StorageService();
    await storage.initForTesting(
      rootDirectory: Directory(
        '${container.path}/Library/Application Support/peerlink',
      ),
    );
    retry = RelayMediaRetryCoordinator(settingsBox: storage.getSettings());
    current = media();
    downloads = 0;
    writes = 0;
    notifications = 0;
    service = ChatMediaRestoreService(
      clock: () => now,
      relayMediaTransfer: const RelayMediaTransferService(),
      relayMediaRetry: retry,
      recoverLocalMedia: storage.recoverMediaFromLegacy,
      findMessage: (_, _) async => current,
      replaceMessage: (peer, _, transform) async {
        final next = transform(current);
        await const ChatDatabaseChatMessageStore().upsert(peer, [
          next.toPersistentJson(),
        ]);
        current = next;
        writes++;
      },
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
      notifyMessageUpdated: (_) {
        notifications++;
      },
      mediaKeyFor: (peer, id) => '$peer::$id',
      isMessageUpdatesClosed: () => false,
    );
  });
  tearDown(() async {
    service.dispose();
    retry.dispose();
    await StorageService.resetForTesting();
    await container.delete(recursive: true);
  });
  Future<String?> download() => service.restoreMediaFromRelay(
    peerId: current.peerId,
    messageId: current.id,
    blobId: 'blob-expiry',
    fileName: current.fileName,
    downloadBlob: (_) async {
      downloads++;
      return RelayBlobDownload(
        id: 'blob-expiry',
        fileName: 'photo.jpg',
        mimeType: 'image/jpeg',
        sizeBytes: 3,
        payload: Uint8List.fromList([1, 2, 3]),
      );
    },
    restoreInBackground: (_, {required isGroup, force = false}) {
      throw StateError('Expired media scheduled a retry');
    },
  );
  Future<String?> once() => service.restoreIncomingRelayMediaOnce(
    current,
    isGroup: current.peerId.startsWith('group:'),
    restoreGroup: download,
    restoreDirect: download,
  );

  for (final peer in ['expiry-peer', 'group:expiry']) {
    test(
      'expired missing $peer performs zero downloads and clears retry',
      () async {
        current = media(peer: peer, path: '/old/missing.jpg');
        final timestamp = current.timestamp;
        await retry.recordFailure(
          peerId: current.peerId,
          messageId: current.id,
          errorKind: 'network',
        );
        expect(await once(), isNull);
        expect(downloads, 0);
        expect(current.transferStatus, RelayTransferStatus.relayExpired);
        expect(current.localFilePath, '/old/missing.jpg');
        expect(current.timestamp, timestamp);
        expect(retry.attemptsForKey('$peer::${current.id}'), 0);
        expect(service.shouldResumeIncomingMedia(current), isFalse);
        expect(notifications, greaterThan(0));
      },
    );
  }
  test(
    'expired placeholder is terminal and does not resume after persistence/restart',
    () async {
      expect(await once(), isNull);
      final restored = Message.fromJson(
        (await const ChatDatabaseChatMessageStore().read(
          current.peerId,
        )).single,
      );
      expect(restored.transferStatus, RelayTransferStatus.relayExpired);
      expect(service.shouldResumeIncomingMedia(restored), isFalse);
      final previousWrites = writes;
      current = restored;
      expect(await once(), isNull);
      expect(writes, previousWrites);
      expect(downloads, 0);
    },
  );
  test('direct download boundary also blocks expired media', () async {
    expect(await download(), isNull);
    expect(downloads, 0);
    expect(current.transferStatus, RelayTransferStatus.relayExpired);
  });
  test('fresh receipt allows download despite old sender timestamp', () async {
    current = media(receivedAt: now.subtract(const Duration(hours: 1)));
    expect(await once(), isNotNull);
    expect(downloads, 1);
    expect(current.mediaReceivedAt, now.subtract(const Duration(hours: 1)));
    expect(current.transferStatus, isNull);
  });
  test(
    'old local source with no thumbnail still opens without Relay',
    () async {
      final path = await storage.saveMediaBytes(
        peerId: current.peerId,
        messageId: current.id,
        fileName: 'photo.jpg',
        bytes: [9, 8, 7],
      );
      current = media(path: path);
      expect(await once(), path);
      expect(downloads, 0);
      expect(await File(path).readAsBytes(), [9, 8, 7]);
      expect(current.thumbnailPath, isNull);
      expect(current.transferStatus, isNull);
    },
  );
  test(
    'manual old outgoing picker-original recovery is single-flight and ignores missing blob route',
    () async {
      const name = 'image_12345678-1234-1234-1234-123456789abc_1790000000.heic';
      final original = File('${container.path}/Documents/picked_images/$name');
      await original.parent.create(recursive: true);
      await original.writeAsBytes([4, 5, 6]);
      current = media(incoming: false, name: name);
      current = Message(
        id: current.id,
        peerId: current.peerId,
        text: name,
        fileName: name,
        incoming: false,
        timestamp: current.timestamp,
        kind: MessageKind.file,
        fileSizeBytes: 3,
      );
      final first = once();
      final second = once();
      expect(second, same(first));
      final path = await first;
      expect(path, isNotNull);
      expect(downloads, 0);
      expect(writes, 1);
      expect(await File(path!).readAsBytes(), [4, 5, 6]);
      expect(await original.readAsBytes(), [4, 5, 6]);
      expect(current.transferStatus, isNull);
    },
  );
  test(
    'incoming media never uses a coincident picked-original match',
    () async {
      const name = 'image_12345678-1234-1234-1234-123456789abc_1790000000.heic';
      final original = File('${container.path}/Documents/picked_images/$name');
      await original.parent.create(recursive: true);
      await original.writeAsBytes([4, 5, 6]);
      current = media(name: name);
      expect(await once(), isNull);
      expect(current.localFilePath, isNull);
      expect(downloads, 0);
      expect(current.transferStatus, RelayTransferStatus.relayExpired);
    },
  );
  test(
    'expired large background media is locally resolved or terminal, never deferred or downloaded',
    () async {
      current = ChatMessageCopy.copy(
        current,
        fileSizeBytes: 50 * 1024 * 1024,
        mimeType: 'video/mp4',
      );
      service.restoreMediaInBackground(
        current,
        isGroup: false,
        restoreInBackground: (_, {required isGroup, force = false}) {
          throw StateError('Unexpected network dispatch');
        },
      );
      await once();
      expect(downloads, 0);
      expect(current.transferStatus, RelayTransferStatus.relayExpired);
      expect(service.isIncomingRelayMediaRestoreInProgress(current), isFalse);
    },
  );
}
