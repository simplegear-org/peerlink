// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/app/composition/chat_inbound_application_composition.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/messaging/reliable_codec.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/sqlite_reliable_delivery_ledger.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart'
    hide ChatMessage;
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:peerlink/features/profile/application/profile_inbound_handler.dart';
import 'package:peerlink/features/notifications/domain/verified_notification_presentation.dart';
import 'package:peerlink/features/notifications/infrastructure/settings_notification_preview_preferences.dart';
import 'package:peerlink/features/notifications/infrastructure/settings_notification_mute_preferences.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';

enum NseWorkload { w1, w2, w3, w4, w5, w6, w7, w8, w9 }

enum NseWorkloadPhase {
  storageReady,
  cryptoReady,
  fixtureReady,
  afterDecrypt,
  beforeChatCommit,
  afterCommit,
  relayResponse,
  ledgerBeforeAck,
  ackNetworkWait,
  afterAck,
  partialCiphertext,
  ciphertextComplete,
  ciphertextStaged,
  mediaDecrypted,
  mediaDownload,
  mediaStored,
  mediaComplete,
  replay,
  beforeDispose,
  afterDispose,
}

typedef NseWorkloadCheckpoint = Future<void> Function(NseWorkloadPhase phase);

/// Diagnostic composition only. The root must be a fresh native-owned temporary
/// directory. All secret/trust ports are explicitly isolated, including sessions.
/// No default platform secure store, path provider or plugin registration runs.
Future<void> runNseRealWorkload(
  Directory temporaryRoot,
  NseWorkload workload, {
  required NseWorkloadCheckpoint checkpoint,
  bool corruptSignature = false,
  bool unavailableRelay = false,
  // Test-only prepared roots are supplied by the native staging adapter or a
  // host harness. Never resolve a production path here.
  Directory? preparedRoot,
  bool prepareOnly = false,
  InboundCancellation? cancellation,
  Duration executionBudget = const Duration(seconds: 18),
  bool previewEnabled = false,
  NotificationMessageKind syntheticMediaKind = NotificationMessageKind.photo,
  int syntheticLocalRecords = 0,
  bool syntheticGroupPhoto = false,
  bool syntheticGroupTextBlob = false,
  int syntheticGroupTextCount = 1,
  bool syntheticHistoricalKey = false,
  bool syntheticKeyUpdate = false,
  bool syntheticGroupKeyRequest = false,
  bool syntheticGroupKeyAck = false,
  String? syntheticProfileControl,
  bool syntheticIgnoredControl = false,
  bool syntheticProfileGroupScope = false,
  bool syntheticRecipientMismatch = false,
  bool syntheticRelayGroup = false,
  Future<void> Function(VerifiedNotificationPresentation)? present,
}) async {
  if (!temporaryRoot.isAbsolute) throw ArgumentError('Absolute root required');
  if (syntheticGroupTextCount < 1 || syntheticGroupTextCount > 10) {
    throw ArgumentError('Invalid synthetic group text count');
  }
  if (syntheticLocalRecords < 0 || syntheticLocalRecords > 2000) {
    throw ArgumentError('Invalid synthetic dataset size');
  }
  final receivingOnly = preparedRoot != null && !prepareOnly;
  final root = preparedRoot ?? await temporaryRoot.createTemp('real-workload-');
  if (!root.isAbsolute) throw ArgumentError('Absolute fixture root required');
  final secrets = _SyntheticSecrets();
  Map<String, dynamic>? fixture;
  if (receivingOnly) {
    fixture =
        jsonDecode(await File('${root.path}/fixture.json').readAsString())
            as Map<String, dynamic>;
    _require(fixture['version'] == 1 && fixture['workload'] == workload.name);
    secrets.values.addAll(Map<String, String>.from(fixture['secrets'] as Map));
    for (final key in [
      CanonicalDatabase.keyName,
      IdentityService.signingKeyStorageKey,
      IdentityService.agreementKeyStorageKey,
      IdentityService.installIdStorageKey,
    ]) {
      _require(secrets.values[key]?.isNotEmpty == true);
    }
    _require(
      await File('${root.path}/${CanonicalDatabase.relativePath}').exists(),
    );
  }
  StorageService createStorage() => StorageService(
    secretStore: secrets,
    // Isolated diagnostic composition; never select a production root.
    // ignore: invalid_use_of_visible_for_testing_member
    rootDirectoryResolver: () async => root,
    prepareMediaTemporary: () =>
        Directory('${root.path}/media-runtime').create(),
  );
  StorageService storage = createStorage();
  ReliableMessagingService? messaging;
  final scopes = <ChatInboundApplicationDependencies>[];
  final transport = _FixtureTransport();
  final requestCancellation = cancellation ?? InboundCancellation();
  Future<void> openReceivingStorage() => storage.initBoundedInbound(
    settingsKeys: [
      PeerAccessControlService.allowMessagesOnlyFromContactsKey,
      PeerAccessControlService.blockedPeersKey,
      SettingsNotificationMutePreferences.storageKey,
      SettingsNotificationPreviewPreferences.storageKey,
      RelayMediaRetryCoordinator.stateKey,
    ],
    groupIds: workload == NseWorkload.w4
        ? [receivingOnly ? fixture!['chatId'] as String : 'group:nse-synthetic']
        : const [],
    media:
        syntheticGroupPhoto ||
        [NseWorkload.w5, NseWorkload.w6, NseWorkload.w7].contains(workload),
  );
  try {
    if (receivingOnly) {
      await openReceivingStorage();
    } else {
      await storage.init();
      await storage.getSettings().put(
        PeerAccessControlService.allowMessagesOnlyFromContactsKey,
        false,
      );
      await SettingsNotificationPreviewPreferences(
        storage.getSettings(),
      ).setEnabled(previewEnabled);
    }
    await checkpoint(NseWorkloadPhase.storageReady);
    final sender = receivingOnly
        ? null
        : IdentityService(keyStore: _SyntheticSecrets());
    final receiver = IdentityService(keyStore: secrets);
    await sender?.initialize();
    await receiver.initialize();
    final cursorKey = 'reliable.relay_cursor.v1.${receiver.nodeId}';
    final cursorBefore = storage.getSettings().get(cursorKey);
    final sending = sender == null
        ? null
        : SessionManager(
            identity: sender,
            crypto: SessionCrypto(),
            signatures: SignatureService(),
            peerIdentityStore: _SyntheticTrust(),
          );
    final receiving = _ObservedSessions(receiver, checkpoint);
    if (receivingOnly) {
      _require(
        await receiving.trustPeerIdentityBundleV3(
          Map<String, dynamic>.from(fixture!['senderBundle'] as Map),
        ),
      );
    }
    await sending?.trustPeerIdentity(
      peerId: receiver.nodeId,
      signingPublicKey: receiver.signingPublicKey,
      agreementPublicKey: receiver.agreementPublicKey,
    );
    await sending?.establishOfflineSession(receiver.nodeId);
    final relay = HttpRelayClient(
      servers: ['https://nse-fixture.invalid'],
      httpClient: transport,
    );
    ReliableMessagingService createMessaging() =>
        ReliableMessagingService(
          relay,
          receiving,
          receiver.nodeId,
          stateBox: storage.getSettings(),
          deliveryLedger: _ObservedLedger(checkpoint),
        )..configureRelayServers([
          'https://nse-fixture.invalid',
        ], startBackgroundWork: false);
    messaging = createMessaging();
    await checkpoint(NseWorkloadPhase.cryptoReady);
    if (workload == NseWorkload.w1) return;

    final count = workload == NseWorkload.w3
        ? 10
        : syntheticGroupTextBlob
        ? syntheticGroupTextCount
        : 1;
    Future<String> Function(String)? groupTextForMessage;
    final mediaSize = syntheticGroupPhoto
        ? 68
        : switch (workload) {
            NseWorkload.w5 => 68,
            NseWorkload.w6 => 3 * 1024 * 1024,
            // Admission applies to ciphertext, including PLDM1 + nonce + MAC.
            NseWorkload.w7 => 8 * 1024 * 1024 - 4096,
            _ => 0,
          };
    var text = 'synthetic text';
    final mediaMetadata = switch (syntheticMediaKind) {
      NotificationMessageKind.photo => ('synthetic.png', 'image/png'),
      NotificationMessageKind.video => ('synthetic.mp4', 'video/mp4'),
      NotificationMessageKind.voice => ('voice_synthetic.m4a', 'audio/mp4'),
      NotificationMessageKind.audio => ('synthetic.wav', 'audio/wav'),
      NotificationMessageKind.file => (
        'synthetic.bin',
        'application/octet-stream',
      ),
      NotificationMessageKind.text => throw ArgumentError(
        'Attachment type required',
      ),
    };
    var chatId = receivingOnly ? fixture!['chatId'] as String : sender!.nodeId;
    if (!receivingOnly) {
      if (syntheticLocalRecords > 0) {
        await storage.getContacts().updateAll((contacts) {
          for (var i = 0; i < syntheticLocalRecords; i++) {
            contacts['noise:$i'] = {'name': 'Synthetic noise $i'};
          }
        });
        await storage.getSettings().put('peerlink.remote_profiles.v1', {
          for (var i = 0; i < syntheticLocalRecords; i++)
            'noise:$i': {'displayName': 'Synthetic profile $i'},
        });
        await storage.getGroupMeta().put('state.v1', {
          for (var i = 0; i < syntheticLocalRecords; i++)
            'group:noise:$i': {
              'isGroup': true,
              'name': 'Synthetic group $i',
              'memberPeerIds': [receiver.nodeId],
              'ownerPeerId': receiver.nodeId,
            },
        });
        for (var i = 0; i < syntheticLocalRecords; i++) {
          final peer = 'group:noise:$i';
          await ChatDatabaseService.instance.upsertChatSummary(peer, {
            'peerId': peer,
            'name': 'Synthetic group $i',
            'unreadCount': 0,
          });
          await ChatDatabaseService.instance.upsertMessages([
            for (var j = 0; j < 5; j++)
              {
                'id': 'noise:$i:$j',
                'peerId': peer,
                'text': 'Synthetic history',
                'incoming': false,
                'isRead': true,
                'kind': 'text',
                'timestamp': DateTime.utc(2026).toIso8601String(),
              },
          ]);
        }
      }
      await storage.getContacts().put(sender!.nodeId, {
        'peerId': sender.nodeId,
        'name': 'Synthetic sender',
        'displayNameSource': 'manual',
      });
      if (workload == NseWorkload.w4) {
        final group = Chat(
          peerId: syntheticRelayGroup
              ? 'group:nse-${receiver.nodeId}'
              : 'group:nse-synthetic',
          name: 'Synthetic group',
          isGroup: true,
          ownerPeerId: sender.nodeId,
          memberPeerIds: [sender.nodeId, receiver.nodeId],
        );
        chatId = group.peerId;
        final keys = GroupKeyService.forSecretStateBox(storage.getGroupKeys());
        await keys.initialize();
        await keys.ensureGroupKey(group.peerId);
        final seed = ChatInboundApplicationComposition.create(
          storage: storage,
          runtime: _ExternalControls(receiver.nodeId),
          account: _UnavailableAccount(),
          profile: _UnavailableProfile(),
          execution: InboundExecution(
            deadline: DateTime.now().add(const Duration(seconds: 18)),
            cancellation: InboundCancellation(),
          ),
        );
        scopes.add(seed);
        await seed.state.summaries.persistChatSummary(group);
        text = (await GroupMessageCryptoService(
          groupKeyService: keys,
          securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
        ).encryptGroupText(groupId: group.peerId, plainText: text))!;
        if (syntheticGroupPhoto || syntheticGroupTextBlob) {
          final encrypted =
              (await GroupMessageCryptoService(
                groupKeyService: keys,
                securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
              ).encryptGroupBytes(
                groupId: group.peerId,
                plainBytes: syntheticGroupTextBlob
                    ? Uint8List.fromList(utf8.encode('synthetic text'))
                    : createNseSyntheticMedia(68),
              ))!;
          final blob = File('${root.path}/synthetic-relay.json');
          await blob.writeAsString(
            jsonEncode({
              'id': 'blob',
              'sizeBytes': encrypted.length,
              'payload': base64Encode(encrypted),
              'fileName': syntheticGroupTextBlob ? 'text.txt' : 'synthetic.png',
            }),
          );
          transport.blob = blob;
          text = ChatOutboundCodec(localPeerIdProvider: () => sender.nodeId)
              .encodeGroupBlobRefPayload(
                groupChat: group,
                messageId: 'm0',
                contentKind: syntheticGroupTextBlob ? 'text' : 'media',
                textPreview: syntheticGroupTextBlob ? 'synthetic text' : null,
                fileName: 'synthetic.png',
                mimeType: 'image/png',
                fileSizeBytes: 68,
                blobId: 'blob',
              );
          text = (await GroupMessageCryptoService(
            groupKeyService: keys,
            securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
          ).encryptGroupText(groupId: group.peerId, plainText: text))!;
          if (syntheticGroupTextBlob) {
            groupTextForMessage = (id) async {
              final ref =
                  ChatOutboundCodec(
                    localPeerIdProvider: () => sender.nodeId,
                  ).encodeGroupBlobRefPayload(
                    groupChat: group,
                    messageId: id,
                    contentKind: 'text',
                    textPreview: 'synthetic text',
                    fileName: 'text.txt',
                    mimeType: 'text/plain',
                    fileSizeBytes: 14,
                    blobId: 'blob',
                  );
              return (await GroupMessageCryptoService(
                groupKeyService: keys,
                securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
              ).encryptGroupText(groupId: group.peerId, plainText: ref))!;
            };
          }
        }
        if (syntheticHistoricalKey) await keys.rotateGroupKey(group.peerId);
        if (syntheticKeyUpdate) {
          final control =
              ChatOutboundCodec(
                localPeerIdProvider: () => sender.nodeId,
              ).encodeGroupKeyPayload(
                groupChat: group,
                groupKeyBase64: base64Encode(List.filled(32, 73)),
                keyVersion: 2,
              );
          transport.envelopes.add(
            await _envelope(sender, receiver, sending!, 'k0', control),
          );
        }
      }
      if (mediaSize > 0 && !syntheticGroupPhoto) {
        // Source-side fixture preparation is measured separately. It raises the
        // process HWM too: never describe that HWM as receiving-only memory.
        final plain = createNseSyntheticMedia(mediaSize);
        final cipher = await sending!.encrypt(receiver.nodeId, plain);
        final framed = Uint8List(33 + mediaSize)
          ..setRange(0, 5, ascii.encode('PLDM1'))
          ..setRange(5, 33 + mediaSize, cipher);
        final blob = File('${root.path}/synthetic-relay.json');
        final sink = blob.openWrite();
        try {
          sink.write('{"id":"blob","sizeBytes":${framed.length},"payload":"');
          // Base64 chunk boundaries are multiples of three, avoiding whole-response
          // allocations in the fake server while retaining the real client decoder.
          for (var offset = 0; offset < framed.length; offset += 12288) {
            final end = (offset + 12288).clamp(0, framed.length);
            sink.write(
              base64Encode(Uint8List.sublistView(framed, offset, end)),
            );
            await sink.flush();
          }
          sink.write('","fileName":${jsonEncode(mediaMetadata.$1)}}');
        } finally {
          await sink.close();
        }
        transport.blob = blob;
        text =
            '${ChatOutboundCodec.directBlobRefPrefix}${jsonEncode({'messageId': 'm0', 'peerId': sender.nodeId, 'blobId': 'blob', 'fileName': mediaMetadata.$1, 'contentKind': 'media', 'fileSizeBytes': mediaSize, 'mimeType': mediaMetadata.$2})}';
      }
      if (syntheticGroupKeyRequest) {
        transport.envelopes.add(
          await _envelope(
            sender,
            receiver,
            sending!,
            'r0',
            ChatOutboundCodec(
              localPeerIdProvider: () => sender.nodeId,
            ).encodeGroupKeyRequestPayload(
              groupId: 'group:fixture-key-request',
              ownerPeerId: receiver.nodeId,
              failedMessageId: 'KEY_REQUEST_PRIVATE_CANARY',
              requestedKeyVersion: 1,
            ),
            kind: 'groupKeyRequest',
          ),
        );
      }
      if (syntheticGroupKeyAck) {
        transport.envelopes.add(
          await _envelope(
            sender,
            receiver,
            sending!,
            'a0',
            ChatOutboundCodec(
              localPeerIdProvider: () => sender.nodeId,
            ).encodeGroupKeyAck('group:fixture-key-ack', 1, 'a' * 64),
            kind: 'groupKeyAck',
          ),
        );
      }
      if (syntheticProfileControl != null) {
        transport.envelopes.add(
          await _envelope(
            sender,
            receiver,
            sending!,
            'p0',
            syntheticProfileControl,
            kind: syntheticIgnoredControl
                ? 'fixtureIgnored'
                : 'profileUsername',
            relayGroupId: syntheticProfileGroupScope
                ? 'group:invalid-scope'
                : null,
          ),
        );
      }
      for (var i = 0; i < count; i++) {
        transport.envelopes.add(
          await _envelope(
            sender,
            receiver,
            sending!,
            'm$i',
            groupTextForMessage == null
                ? text
                : await groupTextForMessage('m$i'),
            recipientOverride: syntheticRecipientMismatch
                ? 'wrong-recipient'
                : null,
            relayGroupId: syntheticRelayGroup && workload == NseWorkload.w4
                ? chatId
                : null,
          ),
        );
      }
    } else {
      transport.envelopes.addAll(
        (fixture!['envelopes'] as List).map(
          (value) =>
              RelayEnvelope.fromJson(Map<String, dynamic>.from(value as Map)),
        ),
      );
      if (mediaSize > 0) {
        transport.blob = File('${root.path}/synthetic-relay.json');
      }
    }
    if (prepareOnly) {
      _require(preparedRoot != null && !receivingOnly);
      await File('${root.path}/fixture.json').writeAsString(
        jsonEncode({
          'version': 1,
          'workload': workload.name,
          'chatId': chatId,
          'senderBundle': sender!.identityBundleV3Json,
          'secrets': secrets.values,
          'envelopes': transport.envelopes.map(_fixtureEnvelopeJson).toList(),
        }),
        flush: true,
      );
      return;
    }
    if (corruptSignature) transport.envelopes.single.signature[0] ^= 1;
    transport.unavailable = unavailableRelay;
    await checkpoint(NseWorkloadPhase.fixtureReady);
    var interruptAfterCommit = workload == NseWorkload.w9;
    var cancelledOnce = false;
    final runtime = _ExternalControls(receiver.nodeId);
    InboundExecution execution({bool immediate = false}) => InboundExecution(
      deadline: DateTime.now().add(immediate ? Duration.zero : executionBudget),
      cancellation: requestCancellation,
      limits: mediaSize == 0
          ? const InboundLimits()
          : const InboundLimits(
              maxBytes: 12 * 1024 * 1024,
              maxBlobBytes: 8 * 1024 * 1024,
            ),
    );
    Future<Uint8List> decryptMedia(
      String peer,
      Uint8List bytes,
      InboundExecution context,
    ) async {
      await checkpoint(NseWorkloadPhase.ciphertextStaged);
      final plain = await messaging!.decryptFromPeerBounded(
        peer,
        bytes,
        context,
      );
      await checkpoint(NseWorkloadPhase.mediaDecrypted);
      return plain;
    }

    Future<InboundRunResult> run(InboundExecution context) async {
      final owner = messaging!;
      final pipeline = owner.createBoundedInbound(
        persist: (envelope, context) async {
          final scope = ChatInboundApplicationComposition.create(
            storage: storage,
            runtime: runtime,
            account: _UnavailableAccount(),
            profile: _UnavailableProfile(),
            execution: context,
            boundedBlobDownload: mediaSize > 0 ? relay : null,
            decryptDirectBytes: decryptMedia,
          );
          scopes.add(scope);
          await checkpoint(NseWorkloadPhase.beforeChatCommit);
          context.check();
          await scope.service.handle(
            ChatMessage.fromReliableEnvelope(envelope),
          );
          await checkpoint(NseWorkloadPhase.afterCommit);
          if (interruptAfterCommit) {
            cancelledOnce = true;
            // W9 stops this modelled execution only. The native request token
            // remains authoritative across the subsequent replay execution.
            context.stop(InboundRunStatus.cancelled);
          }
          // Formatting failure cannot roll back a committed incoming message
          // or suppress its durable ledger/ACK. Original alert is the fallback.
          try {
            return await scope.verifiedNotificationProjection();
          } catch (_) {
            context.check();
            return null;
          }
        },
        notify: (notification) async {
          final projection = notification.presentation;
          if (projection != null) await present?.call(projection);
        },
        drainMedia: (context) async {
          if (scopes.isEmpty) {
            scopes.add(
              ChatInboundApplicationComposition.create(
                storage: storage,
                runtime: runtime,
                account: _UnavailableAccount(),
                profile: _UnavailableProfile(),
                execution: context,
                boundedBlobDownload: relay,
                decryptDirectBytes: decryptMedia,
              ),
            );
          }
          for (final scope in scopes) {
            await scope.drainMedia(context);
          }
        },
      );
      final result = await pipeline.run(context);
      await pipeline.waitForIdle();
      return result;
    }

    transport.beforeAck = (id) async {
      // A separate keyed connection proves durability, rather than a cache read.
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      try {
        CanonicalDatabase.configure(
          db,
          secrets.values[CanonicalDatabase.keyName]!,
        );
        _require(
          db.select('SELECT COUNT(*) n FROM chat_messages WHERE message_id=?', [
                    id,
                  ]).single['n']
                  as int >
              0,
        );
        _require(await SqliteReliableDeliveryLedger().contains(id));
      } finally {
        db.close();
      }
    };
    transport.afterAck = () => checkpoint(NseWorkloadPhase.afterAck);
    transport.blobCheckpoint = checkpoint;
    transport.requestCheckpoint = checkpoint;
    transport.beforeBlob = () => checkpoint(NseWorkloadPhase.mediaDownload);
    final first = await run(execution(immediate: workload == NseWorkload.w8));
    if (cancellation?.isCancelled == true) {
      _require(first.status == InboundRunStatus.cancelled);
      return;
    }
    if (workload == NseWorkload.w8) {
      _require(
        first.status == InboundRunStatus.deadlineReached && transport.acks == 0,
      );
      _require(
        (await ChatDatabaseService.instance.getMessagesAsJson(chatId)).isEmpty,
      );
      return;
    }
    if (workload == NseWorkload.w9) {
      _require(
        cancelledOnce &&
            first.status == InboundRunStatus.cancelled &&
            transport.acks == 0,
      );
      await messaging.dispose();
      messaging = null;
      for (final scope in scopes) {
        scope.dispose();
      }
      scopes.clear();
      await storage.dispose();
      storage = createStorage();
      await openReceivingStorage();
      messaging = createMessaging();
      interruptAfterCommit = false;
      await checkpoint(NseWorkloadPhase.replay);
      _require((await run(execution())).status == InboundRunStatus.completed);
    } else if (!corruptSignature && !unavailableRelay) {
      _require(first.status == InboundRunStatus.completed);
    }
    final rows = await ChatDatabaseService.instance.getMessagesAsJson(chatId);
    if (corruptSignature || unavailableRelay) {
      _require(rows.isEmpty && transport.acks == 0);
      return;
    }
    _require(rows.length == count && transport.acks == count);
    _require(await ChatDatabaseService.instance.unreadMessagesCount() == count);
    if (mediaSize > 0) {
      final path = rows.single['localFilePath'] as String?;
      _require(path != null);
      await checkpoint(NseWorkloadPhase.mediaStored);
      final lease = await storage.acquireMedia(path);
      try {
        _require(lease != null);
        final bytes = await File(lease!.path).readAsBytes();
        _require(bytes.length == mediaSize);
        final image = mediaSize == 68 ? createNseSyntheticMedia(68) : null;
        for (var i = 0; i < bytes.length; i++) {
          _require(bytes[i] == (image == null ? i % 251 : image[i]));
        }
      } finally {
        await lease?.release();
      }
      await checkpoint(NseWorkloadPhase.mediaComplete);
    }
    _require(transport.acks == count);
    _require(storage.getSettings().get(cursorKey) == cursorBefore);
  } finally {
    // Retain owners through pipeline idle. OS kill need not execute this block;
    // no correctness claim depends on temporary-file cleanup after process death.
    try {
      await checkpoint(NseWorkloadPhase.beforeDispose);
    } finally {
      try {
        await messaging?.dispose();
      } finally {
        for (final scope in scopes) {
          scope.dispose();
        }
        try {
          await storage.dispose();
        } finally {
          transport.close();
          secrets.values.clear();
          if (preparedRoot == null) await root.delete(recursive: true);
        }
      }
    }
    await checkpoint(NseWorkloadPhase.afterDispose);
  }
}

void _require(bool value) {
  if (!value) throw StateError('Workload invariant');
}

/// Diagnostic fixture: a valid 1x1 grayscale/alpha PNG or bounded binary bytes.
Uint8List createNseSyntheticMedia(int size) {
  if (size == 68) {
    return base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR4nGNg+A8AAQIBAEK+vGgAAAAASUVORK5CYII=',
    );
  }
  final bytes = Uint8List(size);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = i % 251;
  }
  return bytes;
}

Future<RelayEnvelope> _envelope(
  IdentityService sender,
  IdentityService receiver,
  SessionManager sessions,
  String id,
  String text, {
  String? recipientOverride,
  String? relayGroupId,
  String kind = 'text',
}) async {
  final recipient = recipientOverride ?? receiver.nodeId;
  final ts = DateTime.now().millisecondsSinceEpoch;
  final encrypted = await sessions.encrypt(
    receiver.nodeId,
    Uint8List.fromList(
      utf8.encode(
        jsonEncode({'id': id, 'text': text, 'kind': kind, 'sentAtMs': ts}),
      ),
    ),
  );
  final payload = Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'id': id,
        'type': 'secureMessage',
        'ts': ts,
        'payload': base64Encode(encrypted),
        'senderIdentityBundleV3': sender.identityBundleV3Json,
      }),
    ),
  );
  return RelayEnvelope(
    id: id,
    from: sender.nodeId,
    to: recipient,
    groupId: relayGroupId,
    recipients: relayGroupId == null ? null : [recipient],
    timestampMs: ts,
    ttlSeconds: 86400,
    payload: payload,
    signature: await sessions.signatures.sign(
      relayGroupId != null
          ? buildReliableGroupSignaturePayload(
              envelopeId: id,
              from: sender.nodeId,
              groupId: relayGroupId,
              recipients: [recipient],
              timestampMs: ts,
              ttlSeconds: 86400,
              payload: payload,
            )
          : buildReliableSignaturePayload(
              envelopeId: id,
              from: sender.nodeId,
              to: recipient,
              timestampMs: ts,
              ttlSeconds: 86400,
              payload: payload,
            ),
      sender.signingKeyPair,
    ),
    senderSigningPublicKey: Uint8List.fromList(sender.signingPublicKey.bytes),
  );
}

class _SyntheticSecrets implements SecretStore, IdentityKeyStore {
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

class _SyntheticTrust implements PeerIdentityStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }
}

class _ObservedSessions extends SessionManager {
  _ObservedSessions(IdentityService identity, this.checkpoint)
    : super(
        identity: identity,
        crypto: SessionCrypto(),
        signatures: SignatureService(),
        peerIdentityStore: _SyntheticTrust(),
      );
  final NseWorkloadCheckpoint checkpoint;
  @override
  Future<Uint8List> decrypt(String peerId, Uint8List payload) async {
    final plain = await super.decrypt(peerId, payload);
    await checkpoint(NseWorkloadPhase.afterDecrypt);
    return plain;
  }
}

/// Only external effects are replaced; an unexpected capability fails closed.
class _UnavailableAccount implements InboundAccountPort {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Account control outside fixture');
}

class _UnavailableProfile implements ProfileInboundHandler {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Profile control outside fixture');
}

class _ExternalControls implements GroupFlowRuntimePort {
  _ExternalControls(this.peerId);
  @override
  final String peerId;
  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('External control outside fixture');
}

/// Real HttpRelayClient parsing, bounded HTTP and signatures; fake server bytes.
class _ObservedLedger extends SqliteReliableDeliveryLedger {
  _ObservedLedger(this.checkpoint);
  final NseWorkloadCheckpoint checkpoint;

  @override
  Future<bool> markDeliveredIfAbsent(String envelopeId) async {
    final claimed = await super.markDeliveredIfAbsent(envelopeId);
    // This is before Reliable returns to ACK admission, not inside HTTP send.
    await checkpoint(NseWorkloadPhase.ledgerBeforeAck);
    return claimed;
  }
}

class _FixtureTransport extends http.BaseClient {
  final envelopes = <RelayEnvelope>[];
  File? blob;
  int acks = 0;
  bool unavailable = false;
  Future<void> Function(String)? beforeAck;
  Future<void> Function()? beforeBlob;
  Future<void> Function()? afterAck;
  NseWorkloadCheckpoint? blobCheckpoint;
  NseWorkloadCheckpoint? requestCheckpoint;
  Stream<List<int>> _blobStream() async* {
    var partial = false;
    await for (final chunk in blob!.openRead()) {
      if (!partial && chunk.length > 1) {
        partial = true;
        final split = (chunk.length ~/ 2).clamp(1, 4096);
        yield chunk.sublist(0, split);
        await blobCheckpoint?.call(NseWorkloadPhase.partialCiphertext);
        yield chunk.sublist(split);
      } else {
        yield chunk;
      }
    }
    await blobCheckpoint?.call(NseWorkloadPhase.ciphertextComplete);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _require(request.url.host == 'nse-fixture.invalid');
    final body = await request.finalize().bytesToString();
    if (unavailable) throw const SocketException('Synthetic unavailable');
    // configureRelayServers may publish a prekey in the background. This
    // external fixture deliberately rejects uploads; they are not media reads.
    if (request.url.path == '/relay/blob/upload') {
      return http.StreamedResponse(const Stream.empty(), 503);
    }
    if (request.method == 'GET' && request.url.path == '/relay/blob/blob') {
      await beforeBlob?.call();
      _require(acks >= 1);
      return http.StreamedResponse(
        _blobStream(),
        200,
        contentLength: await blob!.length(),
      );
    }
    final Object response;
    switch (request.url.path) {
      case '/health':
        response = {'ok': true};
      case '/relay/fetch':
        await requestCheckpoint?.call(NseWorkloadPhase.relayResponse);
        response = {
          'messages': envelopes.map(_fixtureEnvelopeJson).toList(),
          'cursor': 'fixture-cursor',
        };
      case '/relay/ack':
        final id = (jsonDecode(body) as Map)['id'] as String;
        await beforeAck?.call(id);
        await requestCheckpoint?.call(NseWorkloadPhase.ackNetworkWait);
        // A delayed synthetic server must honor the same request abort as IOClient.
        // Never turn a late test response into a fictitious accepted ACK.
        if (request is http.AbortableRequest) {
          var aborted = false;
          request.abortTrigger?.then((_) => aborted = true);
          await Future<void>.delayed(Duration.zero);
          if (aborted) throw http.RequestAbortedException(request.url);
        }
        acks++;
        await afterAck?.call();
        response = {'ok': true};
      default:
        throw UnsupportedError('Unexpected transport route');
    }
    final bytes = utf8.encode(jsonEncode(response));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      contentLength: bytes.length,
    );
  }
}

// RelayEnvelope.toJson is the direct-store request shape. A synthetic fetch
// response must retain group fanout metadata, as the deployed Relay does.
Map<String, dynamic> _fixtureEnvelopeJson(RelayEnvelope envelope) => {
  ...envelope.toJson(),
  if (envelope.groupId != null) 'groupId': envelope.groupId,
  if (envelope.recipients != null) 'recipients': envelope.recipients,
};
