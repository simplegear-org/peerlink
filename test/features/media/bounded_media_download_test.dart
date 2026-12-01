// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/messaging/bounded_inbound_pipeline.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/bounded_blob_download.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/features/chat/application/bounded_chat_media_restore.dart';
import 'package:peerlink/features/chat/application/chat_direct_media_crypto_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart'
    hide ChatMessage;
import 'package:peerlink/features/media/infrastructure/encrypted_media_format.dart';
import 'package:sqlite3/sqlite3.dart';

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

void main() {
  late Directory root;
  late StorageService storage;
  late _Secrets secrets;
  late RelayMediaRetryCoordinator retries;
  late HttpRelayClient relay;
  late Uint8List cipher;
  late Uint8List plain;
  late ChatOutboundCodec codec;
  late GroupMessageCryptoService groups;
  late BoundedChatMediaRestore media;
  late Message message;
  late String? published;
  late int requests;
  late List<String> stages;
  late Future<http.StreamedResponse> Function(http.BaseRequest) respond;
  final session = SessionCrypto();
  final key = SecretKey(List.generate(32, (i) => i));
  late InboundCancellation cancellation;
  Future<void> Function()? afterSave;
  Future<void> Function()? beforePublish;
  var recoverAllowed = false;

  InboundExecution execution({
    int bytes = 32 * 1024 * 1024,
    int blobs = 8 * 1024 * 1024,
    Duration time = const Duration(seconds: 30),
  }) => InboundExecution(
    deadline: DateTime.now().add(time),
    cancellation: cancellation,
    limits: InboundLimits(
      maxBytes: bytes,
      maxBlobBytes: blobs,
      finishReserve: Duration.zero,
    ),
  );

  List<int> body({String id = 'blob', int? size}) => utf8.encode(
    jsonEncode({
      'id': id,
      'groupId': 'scope',
      'fileName': 'redacted',
      'mimeType': null,
      'sizeBytes': size ?? cipher.length,
      'payload': base64Encode(cipher),
    }),
  );

  http.StreamedResponse response({
    List<int>? bytes,
    int? length,
    int status = 200,
    int slice = 8191,
  }) {
    final data = bytes ?? body();
    return http.StreamedResponse(
      Stream.fromIterable([
        for (var i = 0; i < data.length; i += slice)
          data.sublist(i, i + slice < data.length ? i + slice : data.length),
      ]),
      status,
      contentLength: length,
    );
  }

  Future<void> seed({
    int size = 3073,
    bool group = false,
    String name = 'photo.jpg',
  }) async {
    plain = Uint8List.fromList(List.generate(size, (i) => (i * 31) % 251));
    cipher = group
        ? (await groups.encryptGroupBytes(
            groupId: 'group:g',
            plainBytes: plain,
          ))!
        : await ChatDirectMediaCryptoService(
            encryptBytes: (_, bytes) => session.encrypt(bytes, key),
            decryptBytes: (_, bytes) => session.decrypt(bytes, key),
          ).encryptForPeer(peerId: 'peer', plainBytes: plain);
    message = Message(
      id: 'message',
      peerId: group ? 'group:g' : 'peer',
      text: '',
      incoming: true,
      timestamp: DateTime.now(),
      kind: MessageKind.file,
      fileName: name,
      fileSizeBytes: size,
      transferId: group
          ? codec.groupBlobTransferId(
              groupId: 'group:g',
              messageId: 'message',
              blobId: 'blob',
            )
          : codec.directBlobTransferId(
              peerId: 'peer',
              messageId: 'message',
              blobId: 'blob',
            ),
    );
    await retries.defer(peerId: message.peerId, messageId: message.id);
    await ChatDatabaseService.instance.replaceMessages(message.peerId, [
      message.toJson(),
    ]);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bounded-media-');
    secrets = _Secrets();
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    await storage.init();
    retries = RelayMediaRetryCoordinator(settingsBox: storage.getSettings());
    codec = ChatOutboundCodec(localPeerIdProvider: () => 'local');
    final keys = GroupKeyService.forSecretStateBox(storage.getGroupKeys());
    await keys.initialize();
    await keys.ensureGroupKey('group:g');
    groups = GroupMessageCryptoService(
      groupKeyService: keys,
      securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
    );
    requests = 0;
    published = null;
    stages = [];
    afterSave = null;
    beforePublish = null;
    recoverAllowed = false;
    cancellation = InboundCancellation();
    respond = (_) async => response();
    relay = HttpRelayClient(
      servers: ['https://one.test'],
      httpClient: MockClient.streaming((request, _) async {
        requests++;
        expect(request.headers.containsKey('range'), false);
        return respond(request);
      }),
    );
    media = BoundedChatMediaRestore(
      download: relay,
      recover: (message) => !recoverAllowed
          ? Future.value(null)
          : storage.boundedMedia.recoverAuthenticatedMedia(
              message.peerId,
              message.id,
              message.fileSizeBytes!,
            ),
      codec: codec,
      retries: retries,
      createStage: () async {
        final lease = await storage.boundedMedia.createEncryptedDownload();
        stages.add(lease.path);
        return lease;
      },
      readStage: (path, max) async {
        expect(await File(path).length(), lessThanOrEqualTo(max));
        return File(path).readAsBytes();
      },
      decryptDirect: (_, bytes, _) => session.decrypt(bytes, key),
      decryptGroup: (group, bytes) =>
          groups.decryptGroupBytes(groupId: group, encryptedBytes: bytes),
      save: (msg, bytes) async {
        final path = await storage.boundedMedia.saveAuthenticatedBytes(
          peerId: msg.peerId,
          messageId: msg.id,
          fileName: msg.fileName!,
          bytes: bytes,
        );
        await afterSave?.call();
        return path;
      },
      publish: (msg, path) async {
        await beforePublish?.call();
        published = path;
        await ChatDatabaseService.instance.replaceMessages(msg.peerId, [
          {
            ...msg.toJson(),
            'localFilePath': path,
            'transferStatus': 'incoming_download_complete',
          },
        ]);
      },
      fail: (_, _) async {},
    );
    await seed();
  });
  tearDown(() async {
    retries.dispose();
    await storage.dispose();
    await StorageService.resetForTesting();
    await root.delete(recursive: true);
  });

  for (final scenario in [
    (name: 'photo.jpg', size: 3073),
    (name: 'video.mp4', size: 3 * 1024 * 1024),
    (name: 'audio.mp3', size: 32768),
    (name: 'voice.m4a', size: 8192),
  ]) {
    test(
      '${scenario.name}: streaming -> PLM1 -> reopen -> authenticated read',
      () async {
        await seed(size: scenario.size, name: scenario.name);
        final result = await media.restore(message, execution());
        expect(result.status, BoundedBlobStatus.complete);
        expect(
          await File(published!).openRead(0, 4).first,
          ascii.encode('PLM1'),
        );
        // Before any explicit plaintext presentation, staging runtime is empty.
        for (final path in stages) {
          expect(await File(path).exists(), false);
          expect(
            await Directory(
              File(path).parent.path,
            ).list().where((e) => !e.path.endsWith('.lease')).toList(),
            isEmpty,
          );
        }
        final path = published!;
        await storage.dispose();
        storage = StorageService(
          secretStore: secrets,
          rootDirectoryResolver: () async => root,
        );
        await storage.init();
        final lease = await storage.acquireMedia(path);
        expect(await File(lease!.path).readAsBytes(), plain);
        await lease.release();
        expect(
          (await ChatDatabaseService.instance.getMessagesAsJson(
            'peer',
          )).single['localFilePath'],
          path,
        );
      },
    );
  }
  test('group attachment authenticates using existing group owner', () async {
    await seed(group: true);
    expect(
      (await media.restore(message, execution())).status,
      BoundedBlobStatus.complete,
    );
    final lease = await storage.acquireMedia(published);
    expect(await File(lease!.path).readAsBytes(), plain);
    await lease.release();
  });
  test(
    'oversized/zero time/insufficient HTTP budget admit no request',
    () async {
      expect(
        (await media.restore(message, execution(blobs: 1))).status,
        BoundedBlobStatus.partial,
      );
      expect(
        (await media.restore(message, execution(time: Duration.zero))).status,
        BoundedBlobStatus.deadlineReached,
      );
      expect(
        (await media.restore(message, execution(bytes: 100))).status,
        BoundedBlobStatus.partial,
      );
      expect(requests, 0);
      expect(published, null);
      expect(retries.isDeferred('peer::message'), true);
    },
  );
  test('stall aborts by deadline without ready media', () async {
    final stream = StreamController<List<int>>();
    addTearDown(stream.close);
    respond = (_) async => http.StreamedResponse(stream.stream, 200);
    final stage = await storage.boundedMedia.createEncryptedDownload();
    final result = await relay.downloadBlobBounded(
      'blob',
      execution(time: const Duration(milliseconds: 120)),
      destination: stage.path,
      maxBytes: 8192,
    );
    expect(result.status, BoundedBlobStatus.deadlineReached);
    expect(published, null);
    await stage.release();
  });
  test(
    'unknown content length enforced, advertised mismatch fails closed',
    () async {
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.complete,
      );
      published = null;
      respond = (_) async => response(length: body().length + 1);
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.invalid,
      );
      expect(published, null);
    },
  );
  for (final corrupt in [
    'cipher',
    'size',
    'id',
    'truncated',
    'duplicate',
    'trailing',
    'overflow',
  ]) {
    test('rejects $corrupt response without canonical publication', () async {
      if (corrupt == 'cipher') cipher[cipher.length - 1] ^= 1;
      respond = (_) async => response(
        bytes: switch (corrupt) {
          'size' => body(size: cipher.length + 1),
          'id' => body(id: 'wrong'),
          'truncated' => body().sublist(0, body().length - 3),
          'duplicate' => utf8.encode(
            '{"id":"bad",${utf8.decode(body()).substring(1)}',
          ),
          'trailing' => [...body(), 120],
          'overflow' => utf8.encode(
            '{"id":"blob","sizeBytes":999999,"payload":"${'AAAA' * 10000}"}',
          ),
          _ => body(),
        },
      );
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.invalid,
      );
      expect(published, null);
      expect(
        await Directory(
          '${root.path}/media/objects',
        ).list(recursive: true).where((e) => e is File).toList(),
        isEmpty,
      );
    });
  }
  test(
    'cancel after durable write then recover complete checkpoint without download',
    () async {
      afterSave = () async => cancellation.cancel();
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.cancelled,
      );
      expect(published, null);
      expect(retries.isDeferred('peer::message'), true);
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      cancellation = InboundCancellation();
      afterSave = null;
      recoverAllowed = true;
      retries = RelayMediaRetryCoordinator(settingsBox: storage.getSettings());
      final previous = media;
      media = BoundedChatMediaRestore(
        download: relay,
        codec: codec,
        createStage: previous.createStage,
        readStage: previous.readStage,
        decryptDirect: previous.decryptDirect,
        decryptGroup: previous.decryptGroup,
        save: previous.save,
        publish: previous.publish,
        fail: previous.fail,
        recover: previous.recover,
        retries: retries,
      );
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.complete,
      );
      expect(
        requests,
        1,
      ); // Canonical reference is a validated complete checkpoint.
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      CanonicalDatabase.configure(
        db,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      expect(db.select('SELECT COUNT(*) n FROM media_objects').single['n'], 1);
      db.close();
    },
  );
  test('parallel replicas: unavailable primary and valid fallback', () async {
    relay.configureServers(['https://one.test', 'https://two.test']);
    respond = (request) async =>
        request.url.host == 'one.test' ? response(status: 404) : response();
    expect(
      (await media.restore(message, execution())).status,
      BoundedBlobStatus.complete,
    );
    expect(requests, 2);
  });
  test(
    'same blob foreground/background contention is retryable and request local',
    () async {
      final entered = Completer<void>();
      final stream = StreamController<List<int>>();
      respond = (_) async {
        entered.complete();
        return http.StreamedResponse(stream.stream, 200);
      };
      final active = media.restore(message, execution());
      await entered.future;
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.partial,
      );
      await expectLater(
        relay.fetchBlob('blob'),
        throwsA(isA<RelayUnavailableException>()),
      );
      cancellation.cancel();
      expect((await active).status, BoundedBlobStatus.cancelled);
      await stream.close();
      cancellation = InboundCancellation();
      respond = (_) async => response();
      expect(
        (await media.restore(message, execution())).status,
        BoundedBlobStatus.complete,
      );
    },
  );
  test(
    'optional drain runs after every durable delivery and projection',
    () async {
      final events = <String>[];
      final pipeline = BoundedInboundPipeline(
        fetch: (_) async => RelayFetchResult(
          messages: [],
          cursor: null,
          hadSuccessfulServer: true,
        ),
        deliver: (_, _) async => const InboundDeliveryOutcome(durable: true),
        notify: (_) async {
          events.add('projection');
        },
        drainMedia: (execution) async {
          events.add('media');
          await media.restore(message, execution);
        },
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(events, ['media']); // Empty batches still recover persisted queue.
      expect(published, isNotNull);
    },
  );
  test('canonical digest conflict is terminal with no replacement', () async {
    expect(
      (await media.restore(message, execution())).status,
      BoundedBlobStatus.complete,
    );
    final original = published;
    final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    final row = db.select('SELECT id FROM media_objects').single;
    db.execute('UPDATE media_objects SET digest=? WHERE id=?', [
      '0' * 64,
      row['id'],
    ]);
    db.close();
    recoverAllowed = true;
    final countBefore = requests;
    published = null;
    expect(
      (await media.restore(message, execution())).status,
      BoundedBlobStatus.storageUnavailable,
    );
    expect(requests, countBefore);
    expect(published, null);
    final id = File(original!).uri.pathSegments.last.split('.').first;
    await expectLater(
      EncryptedMediaFormat.decrypt(
        source: original,
        objectId: id,
        key: base64Decode(secrets.values['peerlink.media.key.v1']!),
        expectedSize: plain.length + 1,
      ),
      throwsFormatException,
    );
  });

  test(
    'interrupted partial ciphertext restarts from zero after owner reopen',
    () async {
      final entered = Completer<void>();
      final delivered = Completer<void>();
      final stream = StreamController<List<int>>();
      respond = (_) async {
        entered.complete();
        return http.StreamedResponse(stream.stream, 200);
      };
      final stage = await storage.boundedMedia.createEncryptedDownload();
      final active = relay.downloadBlobBounded(
        'blob',
        execution(),
        destination: stage.path,
        maxBytes: 8192,
      );
      await entered.future;
      stream.add(
        utf8.encode(
          '{"id":"blob","payload":"${base64Encode(cipher.sublist(0, 1023))}',
        ),
      );
      // Wait for real encrypted writes rather than an arbitrary scheduling delay.
      for (var i = 0; i < 100; i++) {
        final candidates = await stageFileCandidates(stage.path);
        if (candidates.any((file) => file.lengthSync() > 0)) {
          delivered.complete();
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(delivered.isCompleted, true);
      cancellation.cancel();
      expect((await active).status, BoundedBlobStatus.cancelled);
      await stream.close();
      expect(
        await storage.boundedMedia.recoverAuthenticatedMedia(
          'peer',
          'message',
          plain.length,
        ),
        null,
      );
      await stage.release();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      cancellation = InboundCancellation();
      respond = (_) async => response();
      final next = await storage.boundedMedia.createEncryptedDownload();
      expect(
        (await relay.downloadBlobBounded(
          'blob',
          execution(),
          destination: next.path,
          maxBytes: 8192,
        )).status,
        BoundedBlobStatus.complete,
      );
      expect(await File(next.path).readAsBytes(), cipher);
      expect(requests, 2);
      await next.release();
    },
  );

  test(
    'pre-promotion kill evidence is collected through existing GC journal',
    () async {
      const id = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final committed = await storage.boundedMedia.saveAuthenticatedBytes(
        peerId: 'peer',
        messageId: 'other',
        fileName: 'media',
        bytes: plain,
      );
      // Fixture reproduces durable GC reservation followed by unindexed bytes.
      final target = File('${File(committed).parent.parent.path}/aa/$id.plm');
      await target.parent.create(recursive: true);
      expect(target.path, isNot(committed));
      final pending = File('${target.path}.stage');
      await pending.writeAsBytes([80, 76, 77, 49, 1], flush: true);
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      CanonicalDatabase.configure(
        db,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      db.execute('INSERT INTO media_gc VALUES (?)', [id]);
      db.close();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      expect(await pending.exists(), false);
      expect(await File(committed).exists(), true);
    },
  );
}

Future<List<File>> stageFileCandidates(String path) async =>
    Directory(File(path).parent.path)
        .list()
        .where((entry) => entry is File && entry.path.startsWith(path))
        .cast<File>()
        .toList();
