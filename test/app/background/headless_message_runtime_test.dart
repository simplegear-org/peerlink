import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/app/composition/headless_message_runtime.dart';
import 'package:peerlink/core/messaging/reliable_codec.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/group_key_delivery.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';

class _IdentityKeys implements IdentityKeyStore, SecretStore {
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

class _Relay extends Fake implements RelayClient {
  final envelopes = <RelayEnvelope>[];
  final blobs = <String, RelayBlobDownload>{};
  final acknowledgements = <String>[];
  final outbound = <RelayEnvelope>[];
  bool acceptOutbound = true;
  Future<void> Function(String id)? beforeAck;
  var blobFetches = 0;
  @override
  void configureServers(List<String> servers) {}
  @override
  Future<RelayWriteReceipt> store(
    RelayEnvelope envelope, {
    List<String> preferredServers = const [],
  }) async {
    outbound.add(envelope);
    return RelayWriteReceipt(
      objectId: envelope.id,
      attemptedRelayIds: ['https://relay.test'],
      successfulRelayIds: acceptOutbound ? ['https://relay.test'] : [],
      failedRelayReasons: acceptOutbound
          ? {}
          : {'https://relay.test': 'offline'},
      requiredSuccessCount: 1,
      quorumSatisfied: acceptOutbound,
      completedAt: DateTime.now(),
    );
  }

  @override
  Future<RelayFetchResult> fetch(
    String recipientId, {
    String? cursor,
    int limit = 100,
  }) async =>
      RelayFetchResult(messages: List.of(envelopes), cursor: 'cursor-1');
  @override
  Future<RelayAckReceipt> ack(
    RelayAck ack, {
    List<String> relayServers = const [],
  }) async {
    await beforeAck?.call(ack.id);
    acknowledgements.add(ack.id);
    return const RelayAckReceipt(
      successfulServerUrls: ['https://relay.test'],
      failedServerUrls: [],
    );
  }

  @override
  Future<void> storeBlob(
    RelayBlobUploadEnvelope envelope, {
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async {}
  @override
  Future<RelayBlobDownload> fetchBlob(
    String blobId, {
    List<String>? relayServers,
    void Function({
      required int receivedBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async {
    blobFetches += 1;
    return blobs[blobId] ?? RelayBlobDownload.notFound(blobId);
  }
}

class _Summaries extends ChatDatabaseSummaryStore {
  bool failWrites = false;
  @override
  Future<void> save(String peerId, Map<String, dynamic> json) async {
    if (failWrites) throw StateError('injected durable summary failure');
    await super.save(peerId, json);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late StorageService storage;
  late HeadlessMessageRuntime runtime;
  late IdentityService sender;
  late IdentityService recipient;
  late SessionManager senderSessions;
  late _Relay relay;
  late _Summaries summaries;
  const groupId = 'group:headless';
  late Chat group;
  late ChatOutboundCodec codec;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'peerlink-headless-inbound-',
    );
    storage = StorageService(
      secretStore: _IdentityKeys(),
      rootDirectoryResolver: () async => directory,
    );
    await storage.init();
    await storage.getSettings().put(
      PeerAccessControlService.allowMessagesOnlyFromContactsKey,
      false,
    );
    await storage.getSettings().put('relay_servers', ['https://relay.test']);
    final identity = IdentityService(keyStore: _IdentityKeys());
    await identity.initialize();
    recipient = identity;
    sender = IdentityService(keyStore: _IdentityKeys());
    await sender.initialize();
    senderSessions = SessionManager(
      identity: sender,
      crypto: SessionCrypto(),
      signatures: SignatureService(),
    );
    await senderSessions.trustPeerIdentity(
      peerId: identity.nodeId,
      signingPublicKey: identity.signingPublicKey,
      agreementPublicKey: identity.agreementPublicKey,
    );
    await senderSessions.establishOfflineSession(identity.nodeId);
    relay = _Relay();
    summaries = _Summaries();
    runtime = await HeadlessMessageRuntime.create(
      storage: storage,
      identityService: identity,
      relay: relay,
      summaryStore: summaries,
    );
    group = Chat(
      peerId: groupId,
      name: 'Headless group',
      isGroup: true,
      ownerPeerId: sender.nodeId,
      memberPeerIds: [sender.nodeId, identity.nodeId],
    );
    codec = ChatOutboundCodec(localPeerIdProvider: () => sender.nodeId);
    runtime.inboundDependencies.state.chats[groupId] = group;
    await runtime.inboundDependencies.state.summaries.persistChatSummary(group);
  });
  tearDown(() async {
    await runtime.dispose();
    await storage.dispose();
    await directory.delete(recursive: true);
  });

  Future<void> deliver(
    String text, {
    String id = 'message-1',
    String kind = 'text',
    bool encrypted = false,
    bool wake = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    var payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode({'id': id, 'text': text, 'kind': kind, 'sentAtMs': now}),
      ),
    );
    final self = runtime.messaging.selfId;
    if (encrypted) payload = await senderSessions.encrypt(self, payload);
    final bytes = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'id': id,
          'type': encrypted ? 'secureMessage' : 'plainMessage',
          'ts': now,
          'payload': base64Encode(payload),
          'senderIdentityBundleV3': sender.identityBundleV3Json,
        }),
      ),
    );
    final signature = await senderSessions.signatures.sign(
      buildReliableSignaturePayload(
        envelopeId: id,
        from: sender.nodeId,
        to: self,
        timestampMs: now,
        ttlSeconds: 86400,
        payload: bytes,
      ),
      sender.signingKeyPair,
    );
    relay.envelopes
      ..clear()
      ..add(
        RelayEnvelope(
          id: id,
          from: sender.nodeId,
          to: self,
          timestampMs: now,
          ttlSeconds: 86400,
          payload: bytes,
          signature: signature,
          senderSigningPublicKey: Uint8List.fromList(
            sender.signingPublicKey.bytes,
          ),
        ),
      );
    if (wake) {
      await runtime.backgroundMessageSync.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
      );
    } else {
      await runtime.messaging.pollRelay();
    }
  }

  Future<List<Map<String, dynamic>>> messages(String peer) =>
      ChatDatabaseService.instance.getMessagesAsJson(peer);

  test('direct message is durable before successful ACK', () async {
    await deliver('direct');
    expect((await messages(sender.nodeId)).single['text'], 'direct');
    expect(relay.acknowledgements, contains('message-1'));
    expect((await summaries.get(sender.nodeId))!['unreadCount'], 1);
  });
  test(
    'encrypted direct uses the real identity/session decrypt path',
    () async {
      await deliver('encrypted direct', encrypted: true);
      expect(
        (await messages(sender.nodeId)).single['text'],
        'encrypted direct',
      );
      expect(relay.acknowledgements, contains('message-1'));
    },
  );
  test('group text is persisted by the shared group processor', () async {
    await deliver(
      codec.encodeGroupMessagePayload(
        groupChat: group,
        messageId: 'group-1',
        text: 'group text',
      ),
    );
    expect((await messages(groupId)).single['text'], 'group text');
    expect(relay.acknowledgements, contains('message-1'));
  });
  test(
    'encrypted group decrypts and persists through the same processor',
    () async {
      final state = runtime.inboundDependencies.state;
      await state.keys.ensureGroupKey(groupId);
      const text = 'group secret';
      final encrypted = await state.crypto.encryptGroupText(
        groupId: groupId,
        plainText: text,
      );
      await deliver(encrypted!, encrypted: true);
      expect((await messages(groupId)).single['text'], 'group secret');
      expect(relay.acknowledgements, contains('message-1'));
    },
  );
  test('group key update is persisted with its monotonic version', () async {
    final key = base64Encode(List.filled(32, 17));
    await deliver(
      codec.encodeGroupKeyPayload(
        groupChat: group,
        groupKeyBase64: key,
        keyVersion: 3,
      ),
      kind: 'groupKey',
      encrypted: true,
    );
    expect(runtime.inboundDependencies.state.keys.keyForGroup(groupId), key);
    expect(
      storage.getGroupKeys().get('peerlink.group_key_version.v2.$groupId'),
      3,
    );
    expect(relay.acknowledgements, contains('message-1'));
  });
  test(
    'signed plaintext key control has no storage or relay ACK effect',
    () async {
      await deliver(
        codec.encodeGroupKeyPayload(
          groupChat: group,
          groupKeyBase64: base64Encode(List.filled(32, 33)),
          keyVersion: 3,
          requestAck: true,
        ),
        kind: 'groupKey',
      );
      expect(
        runtime.inboundDependencies.state.keys.keyForGroup(groupId),
        isNull,
      );
      expect(relay.acknowledgements, isEmpty);
      expect(await messages(groupId), isEmpty);
    },
  );
  test(
    'a background wake persists and sends a storage ACK without a UI',
    () async {
      final key = base64Encode(List.filled(32, 72));
      final wakes = <AcceptedGroupKeyControl>[];
      runtime.messaging.setAcceptedGroupKeyControlHandler((event) async {
        expect(relay.outbound.last.to, event.recipient);
        expect(event.relayServers, ['https://relay.test']);
        wakes.add(event);
      });
      await deliver(
        codec.encodeGroupKeyPayload(
          groupChat: group,
          groupKeyBase64: key,
          keyVersion: 3,
          requestAck: true,
          issuedMembers: group.memberPeerIds,
        ),
        kind: 'groupKey',
        encrypted: true,
        wake: true,
      );
      expect(
        await runtime.inboundDependencies.state.keys.loadKey(groupId, 3),
        key,
      );
      expect(relay.acknowledgements, ['message-1']);
      final packet = relay.outbound.single;
      expect(packet.ttlSeconds, 2592000);
      final wire = jsonDecode(utf8.decode(packet.payload)) as Map;
      expect(wire['type'], 'secureMessage');
      final ack = await senderSessions.decrypt(
        recipient.nodeId,
        base64Decode(wire['payload'] as String),
      );
      final body = jsonDecode(utf8.decode(ack)) as Map;
      expect(body['kind'], 'groupKeyAck');
      expect(
        ChatOutboundCodec.decodeGroupKeyAck(body['text'] as String),
        containsPair('keyFingerprint', groupKeyFingerprint(key)),
      );
      expect(wakes.single.groupId, groupId);
      expect(wakes.single.version, 3);
      expect(await messages(groupId), isEmpty);
      expect(runtime.inboundDependencies.notificationProjection(), isNull);
    },
  );
  test(
    'secure group key ACK is a silent non-message headless control',
    () async {
      final key = base64Encode(List.filled(32, 77));
      group.adminPeerIds = [recipient.nodeId];
      await runtime.inboundDependencies.state.summaries.persistChatSummary(
        group,
      );
      await deliver(
        codec.encodeGroupKeyAck(groupId, 1, groupKeyFingerprint(key)),
        kind: 'groupKeyAck',
        encrypted: true,
        id: 'queued-storage-ack',
      );
      expect(relay.acknowledgements, ['queued-storage-ack']);
      expect(await messages(groupId), isEmpty);
      expect(await messages(sender.nodeId), isEmpty);
      expect(runtime.inboundDependencies.notificationProjection(), isNull);
    },
  );
  test(
    'an expired wake and rejected Relay store recover on a later wake after restart',
    () async {
      final material = base64Encode(List.filled(32, 70));
      await deliver(
        codec.encodeGroupKeyPayload(
          groupChat: group,
          groupKeyBase64: material,
          keyVersion: 4,
          requestAck: true,
          issuedMembers: group.memberPeerIds,
        ),
        kind: 'groupKey',
        encrypted: true,
      );
      await runtime.inboundDependencies.groups.drainAcknowledgements(
        DateTime.utc(2000),
      );
      expect(relay.outbound, isEmpty);
      expect(
        await runtime.inboundDependencies.state.keys.loadKey(groupId, 4),
        material,
      );

      var wakes = 0;
      void observeWakes({bool fail = false}) =>
          runtime.messaging.setAcceptedGroupKeyControlHandler((_) async {
            wakes++;
            if (fail) throw StateError('injected push dispatch failure');
          });
      observeWakes();
      relay.acceptOutbound = false;
      relay.envelopes.clear();
      await runtime.backgroundMessageSync.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
      );
      expect(relay.outbound, hasLength(1));
      expect(wakes, 0);

      await runtime.dispose();
      runtime = await HeadlessMessageRuntime.create(
        storage: storage,
        identityService: recipient,
        relay: relay,
        summaryStore: summaries,
      );
      observeWakes(fail: true);
      relay.acceptOutbound = true;
      await runtime.backgroundMessageSync.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
      );
      expect(
        relay.outbound.map((envelope) => envelope.id),
        List.filled(2, relay.outbound.first.id),
      );
      expect(wakes, 1);
      expect(
        storage.getSettings().get('reliable.pending_operations.v1'),
        isEmpty,
      );
      expect(await messages(groupId), isEmpty);
    },
  );
  test(
    'membership add and remove persist the same authority-checked group state',
    () async {
      final updated = Chat.fromJson(group.toJson());
      updated.memberPeerIds = [...group.memberPeerIds, 'added-peer'];
      await deliver(
        codec.encodeGroupMembersPayload(
          groupChat: updated,
          action: 'add',
          changedPeerIds: ['added-peer'],
        ),
      );
      expect(
        runtime.inboundDependencies.state.summaries
            .knownGroupChat(groupId)!
            .memberPeerIds,
        contains('added-peer'),
      );
      updated.memberPeerIds = updated.memberPeerIds
          .where((id) => id != 'added-peer')
          .toList();
      await deliver(
        codec.encodeGroupMembersPayload(
          groupChat: updated,
          action: 'group_remove_member',
          changedPeerIds: ['added-peer'],
        ),
        id: 'remove-1',
      );
      expect(
        runtime.inboundDependencies.state.summaries
            .knownGroupChat(groupId)!
            .memberPeerIds,
        isNot(contains('added-peer')),
      );
      expect(relay.acknowledgements, containsAll(['message-1', 'remove-1']));
    },
  );
  test('owner admin control persists role and delegation version', () async {
    group.memberPeerIds = [...group.memberPeerIds, 'another-admin'];
    await runtime.inboundDependencies.state.summaries.persistChatSummary(group);
    final updated = Chat.fromJson(group.toJson());
    updated.adminPeerIds = ['another-admin'];
    updated.delegationVersion = 2;
    await deliver(
      codec.encodeGroupMembersPayload(
        groupChat: updated,
        action: 'set_admin',
        changedPeerIds: ['another-admin'],
      ),
    );
    final restored = runtime.inboundDependencies.state.summaries.knownGroupChat(
      groupId,
    )!;
    expect(restored.adminPeerIds, ['another-admin']);
    expect(restored.delegationVersion, 2);
    expect(relay.acknowledgements, contains('message-1'));
  });

  test(
    'headless role control commits its storage ACK obligation before transport ACK',
    () async {
      group.memberPeerIds = [...group.memberPeerIds, 'new-admin'];
      await runtime.inboundDependencies.state.summaries.persistChatSummary(
        group,
      );
      final material = base64Encode(List.filled(32, 5));
      await deliver(
        codec.encodeGroupKeyPayload(
          groupChat: group,
          groupKeyBase64: material,
          keyVersion: 4,
          requestAck: true,
          issuedMembers: group.memberPeerIds,
        ),
        kind: 'groupKey',
        encrypted: true,
      );
      final updated = Chat.fromJson(group.toJson())
        ..adminPeerIds = ['new-admin']
        ..delegationVersion = 2;
      final ack = (
        groupId: groupId,
        version: 4,
        fingerprint: groupKeyFingerprint(material),
        peer: 'new-admin',
        ack: true,
      );
      final ledger = runtime.inboundDependencies.state.keys.deliveryStore!;
      relay.beforeAck = (id) async {
        if (id == 'role-1') expect(await ledger.owesAck(ack), isTrue);
      };
      await deliver(
        codec.encodeGroupMembersPayload(
          groupChat: updated,
          action: 'set_admin',
          changedPeerIds: ['new-admin'],
        ),
        id: 'role-1',
        kind: 'groupMembers',
        wake: true,
      );
      expect(relay.acknowledgements, contains('role-1'));
      await runtime.dispose();
      runtime = await HeadlessMessageRuntime.create(
        storage: storage,
        identityService: recipient,
        relay: relay,
        summaryStore: summaries,
      );
      expect(
        await runtime.inboundDependencies.state.keys.deliveryStore!.owesAck(
          ack,
        ),
        isTrue,
      );
    },
  );
  test(
    'owner group deletion persists tombstone and removes local history',
    () async {
      await deliver(
        codec.encodeGroupMessagePayload(
          groupChat: group,
          messageId: 'group-1',
          text: 'group text',
        ),
      );
      await deliver(
        codec.encodeGroupChatDeletePayload(group),
        id: 'delete-1',
        kind: 'groupChatDelete',
      );
      expect(
        runtime.inboundDependencies.state.summaries.isGroupDeleted(groupId),
        true,
      );
      expect(await messages(groupId), isEmpty);
      expect(await summaries.get(groupId), isNull);
      expect(relay.acknowledgements, contains('delete-1'));
    },
  );
  test(
    'persistence failure does not ACK or advance durable cursor; retry persists once',
    () async {
      summaries.failWrites = true;
      final text = codec.encodeGroupMessagePayload(
        groupChat: group,
        messageId: 'group-1',
        text: 'durable group',
      );
      await deliver(text);
      expect(relay.acknowledgements, isEmpty);
      expect(runtime.inboundDependencies.state.lastDeliveredMessage, isNull);
      expect(
        storage.getSettings().get(
          'reliable.relay_cursor.v1.${runtime.messaging.selfId}',
        ),
        isNull,
      );
      expect(
        storage.getSettings().get('reliable.delivered_envelopes.v1'),
        isNull,
      );
      summaries.failWrites = false;
      await runtime.messaging.pollRelay();
      expect((await messages(groupId)).length, 1);
      expect(relay.acknowledgements, contains('message-1'));
    },
  );
  test(
    'direct persistence failure leaves notification and ACK untouched',
    () async {
      summaries.failWrites = true;
      await deliver('retry direct', encrypted: true);
      expect(relay.acknowledgements, isEmpty);
      expect(runtime.inboundDependencies.state.lastDeliveredMessage, isNull);
      expect(await runtime.messaging.pollRelay(), 0);
      summaries.failWrites = false;
      expect(await runtime.messaging.pollRelay(), 1);
      expect((await messages(sender.nodeId)).length, 1);
      expect(
        runtime.inboundDependencies.state.lastDeliveredMessage?.text,
        'retry direct',
      );
      expect(relay.acknowledgements, contains('message-1'));
    },
  );
  test(
    'membership persistence failure retries real state before ACK',
    () async {
      final updated = Chat.fromJson(group.toJson());
      updated.memberPeerIds = [...group.memberPeerIds, 'new-member'];
      summaries.failWrites = true;
      await deliver(
        codec.encodeGroupMembersPayload(
          groupChat: updated,
          action: 'add',
          changedPeerIds: ['new-member'],
        ),
      );
      expect(relay.acknowledgements, isEmpty);
      expect(
        runtime.inboundDependencies.state.summaries
            .knownGroupChat(groupId)!
            .memberPeerIds,
        isNot(contains('new-member')),
      );
      summaries.failWrites = false;
      await runtime.messaging.pollRelay();
      expect(
        runtime.inboundDependencies.state.summaries
            .knownGroupChat(groupId)!
            .memberPeerIds,
        contains('new-member'),
      );
      expect(relay.acknowledgements, contains('message-1'));
    },
  );
  test('removing this device durably removes its membership', () async {
    final updated = Chat.fromJson(group.toJson());
    updated.memberPeerIds = [sender.nodeId];
    await deliver(
      codec.encodeGroupMembersPayload(
        groupChat: updated,
        action: 'group_remove_member',
        changedPeerIds: [runtime.messaging.selfId],
      ),
    );
    expect(
      runtime.inboundDependencies.state.summaries
          .knownGroupChat(groupId)!
          .memberPeerIds,
      [sender.nodeId],
    );
    expect(relay.acknowledgements, contains('message-1'));
  });
  test(
    'group media metadata and resumable queue are durable before ACK',
    () async {
      final ref = codec.encodeGroupBlobRefPayload(
        groupChat: group,
        messageId: 'media-1',
        contentKind: 'media',
        fileName: 'photo.jpg',
        mimeType: 'image/jpeg',
        fileSizeBytes: 4096,
        blobId: 'blob-1',
      );
      await deliver(
        codec.encodeGroupMessagePayload(
          groupChat: group,
          messageId: 'media-1',
          text: ref,
        ),
      );
      final stored = (await messages(groupId)).single;
      expect(stored['fileName'], 'photo.jpg');
      expect(stored['transferId'], contains('blob-1'));
      final retries = RelayMediaRetryCoordinator(
        settingsBox: storage.getSettings(),
      );
      expect(
        retries.isDeferred(
          RelayMediaRetryCoordinator.mediaKey(groupId, 'media-1'),
        ),
        true,
      );
      expect(relay.acknowledgements, contains('message-1'));
      expect(relay.blobFetches, 0);
      await runtime.messaging.pollRelay();
      expect((await messages(groupId)).length, 1);
      expect(relay.blobFetches, 0);
    },
  );
  test('unavailable group avatar is not successfully ACKed', () async {
    await deliver(
      codec.encodeGroupMembersPayload(
        groupChat: group,
        action: 'avatar',
        changedPeerIds: [],
        avatarBlobId: 'missing-avatar',
        avatarMimeType: 'image/png',
      ),
    );
    expect(relay.acknowledgements, isEmpty);
  });
  test(
    'encrypted group avatar is decrypted and saved by the shared handler',
    () async {
      final state = runtime.inboundDependencies.state;
      await state.keys.ensureGroupKey(groupId);
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final ciphertext = await state.crypto.encryptGroupBytes(
        groupId: groupId,
        plainBytes: bytes,
      );
      relay.blobs['avatar-1'] = RelayBlobDownload(
        id: 'avatar-1',
        fileName: 'avatar.png',
        mimeType: 'image/png',
        sizeBytes: ciphertext!.length,
        payload: ciphertext,
      );
      await deliver(
        codec.encodeGroupMembersPayload(
          groupChat: group,
          action: 'avatar',
          changedPeerIds: [],
          avatarBlobId: 'avatar-1',
          avatarMimeType: 'image/png',
        ),
      );
      final saved = state.summaries.knownGroupChat(groupId)!.avatarPath!;
      expect(await storage.readMediaBytes(saved, bytes.length), bytes);
      expect(relay.acknowledgements, contains('message-1'));
    },
  );
  test(
    'group membership and replay result survive runtime reconstruction',
    () async {
      final updated = Chat.fromJson(group.toJson());
      updated.memberPeerIds = [...group.memberPeerIds, 'durable-member'];
      await deliver(
        codec.encodeGroupMembersPayload(
          groupChat: updated,
          action: 'add',
          changedPeerIds: ['durable-member'],
        ),
      );
      await runtime.dispose();
      runtime = await HeadlessMessageRuntime.create(
        storage: storage,
        identityService: recipient,
        relay: relay,
        summaryStore: summaries,
      );
      expect(
        runtime.inboundDependencies.state.chats[groupId]!.memberPeerIds,
        contains('durable-member'),
      );
      await runtime.messaging.pollRelay();
      expect(
        runtime.inboundDependencies.state.chats[groupId]!.memberPeerIds,
        contains('durable-member'),
      );
    },
  );
  test(
    'duplicate group envelope has one durable message and unread result',
    () async {
      await deliver(
        codec.encodeGroupMessagePayload(
          groupChat: group,
          messageId: 'group-1',
          text: 'once',
        ),
      );
      await runtime.messaging.pollRelay();
      expect((await messages(groupId)).length, 1);
      expect((await summaries.get(groupId))!['unreadCount'], 1);
    },
  );
}
