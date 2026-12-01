// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'dart:typed_data';

import 'reliable_messaging_service.dart';
import 'reliable_envelope_retention.dart';
import 'reliable_operation_id.dart';
import '../relay/relay_models.dart';
import '../runtime/file_read_isolate.dart';
import '../runtime/network_event_bus.dart';
import '../runtime/network_event.dart';
import '../runtime/server_update_parser.dart';
import '../relay/peer_relay_directory.dart';

typedef ChatServiceControlHandler =
    FutureOr<bool> Function(ChatMessage message);

String resolveIncomingChatTargetPeerId({
  required String sourcePeerId,
  String? groupId,
}) {
  final normalizedGroupId = groupId?.trim();
  if (normalizedGroupId != null && normalizedGroupId.isNotEmpty) {
    return normalizedGroupId;
  }
  return sourcePeerId;
}

/// Базовая доменная модель входящего/исходящего chat payload,
/// общая для direct и group delivery paths.
class ChatMessage {
  final String id;
  final String peerId;
  final String? senderPeerId;
  final int sentAtMs;
  final String text;
  final String kind;
  final String? fileName;
  final String? mimeType;
  final String? fileDataBase64;
  final String? transferId;
  final int? totalBytes;
  final String? replyToMessageId;
  final String? replyToSenderPeerId;
  final String? replyToSenderLabel;
  final String? replyToTextPreview;
  final String? replyToKind;
  final int? chunkIndex;
  final int? totalChunks;
  final String? chunkDataBase64;

  ChatMessage({
    required this.id,
    required this.peerId,
    this.senderPeerId,
    int? sentAtMs,
    required this.text,
    this.kind = 'text',
    this.fileName,
    this.mimeType,
    this.fileDataBase64,
    this.transferId,
    this.totalBytes,
    this.replyToMessageId,
    this.replyToSenderPeerId,
    this.replyToSenderLabel,
    this.replyToTextPreview,
    this.replyToKind,
    this.chunkIndex,
    this.totalChunks,
    this.chunkDataBase64,
  }) : sentAtMs = sentAtMs ?? DateTime.now().millisecondsSinceEpoch;

  DateTime get sentAt => DateTime.fromMillisecondsSinceEpoch(sentAtMs);

  Map<String, dynamic> toJson() => {
    'id': id,
    'peerId': peerId,
    'senderPeerId': senderPeerId,
    'sentAtMs': sentAtMs,
    'text': text,
    'kind': kind,
    'fileName': fileName,
    'mimeType': mimeType,
    'fileDataBase64': fileDataBase64,
    'transferId': transferId,
    'totalBytes': totalBytes,
    'replyToMessageId': replyToMessageId,
    'replyToSenderPeerId': replyToSenderPeerId,
    'replyToSenderLabel': replyToSenderLabel,
    'replyToTextPreview': replyToTextPreview,
    'replyToKind': replyToKind,
    'chunkIndex': chunkIndex,
    'totalChunks': totalChunks,
    'chunkDataBase64': chunkDataBase64,
  };

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    return ChatMessage(
      id: json['id'] as String,
      peerId: json['peerId'] as String,
      senderPeerId: json['senderPeerId'] as String?,
      sentAtMs: _parseSentAtMs(json['sentAtMs']),
      text: json['text'] as String,
      kind: json['kind'] as String? ?? 'text',
      fileName: json['fileName'] as String?,
      mimeType: json['mimeType'] as String?,
      fileDataBase64: json['fileDataBase64'] as String?,
      transferId: json['transferId'] as String?,
      totalBytes: json['totalBytes'] as int?,
      replyToMessageId: json['replyToMessageId'] as String?,
      replyToSenderPeerId: json['replyToSenderPeerId'] as String?,
      replyToSenderLabel: json['replyToSenderLabel'] as String?,
      replyToTextPreview: json['replyToTextPreview'] as String?,
      replyToKind: json['replyToKind'] as String?,
      chunkIndex: json['chunkIndex'] as int?,
      totalChunks: json['totalChunks'] as int?,
      chunkDataBase64: json['chunkDataBase64'] as String?,
    );
  }

  factory ChatMessage.fromReliableEnvelope(ReliableMessageEnvelope envelope) {
    final payload = envelope.payload;
    final id = payload['id'];
    final text = payload['text'];
    if (id is! String || text is! String) {
      throw const FormatException('Invalid chat payload fields');
    }
    return ChatMessage(
      id: id,
      peerId: resolveIncomingChatTargetPeerId(
        sourcePeerId: envelope.fromPeerId,
        groupId: envelope.groupId,
      ),
      senderPeerId: envelope.fromPeerId,
      sentAtMs:
          ChatMessage._parseSentAtMs(payload['sentAtMs']) ??
          envelope.timestampMs,
      text: text,
      kind: payload['kind'] as String? ?? 'text',
      fileName: payload['fileName'] as String?,
      mimeType: payload['mimeType'] as String?,
      fileDataBase64: payload['fileDataBase64'] as String?,
      transferId: payload['transferId'] as String?,
      totalBytes: payload['totalBytes'] as int?,
      replyToMessageId: payload['replyToMessageId'] as String?,
      replyToSenderPeerId: payload['replyToSenderPeerId'] as String?,
      replyToSenderLabel: payload['replyToSenderLabel'] as String?,
      replyToTextPreview: payload['replyToTextPreview'] as String?,
      replyToKind: payload['replyToKind'] as String?,
      chunkIndex: payload['chunkIndex'] as int?,
      totalChunks: payload['totalChunks'] as int?,
      chunkDataBase64: payload['chunkDataBase64'] as String?,
    );
  }

  static int? _parseSentAtMs(Object? value) {
    final timestamp = value is int ? value : int.tryParse('$value');
    if (timestamp == null || timestamp < 0 || timestamp > 253402300799999) {
      return null;
    }
    return timestamp;
  }
}

class ChatSendReceipt {
  final bool sent;
  final List<String> relayServers;
  final RelayWriteReceipt? relayWriteReceipt;

  const ChatSendReceipt({
    required this.sent,
    required this.relayServers,
    this.relayWriteReceipt,
  });

  static const empty = ChatSendReceipt(sent: false, relayServers: <String>[]);
}

enum ChatPayloadTargetKind { direct, group }

class ChatService {
  Future<List<Map<String, dynamic>>> issueGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  }) => _messaging.issueGroupAdminDelegations(
    groupId: groupId,
    ownerPeerId: ownerPeerId,
    adminPeerIds: adminPeerIds,
    delegationVersion: delegationVersion,
  );
  final ReliableMessagingService _messaging;
  final NetworkEventBus _eventBus;
  final PeerRelayDirectory? _peerRelayDirectory;
  final ServerUpdateParser _serverUpdateParser;
  late final StreamSubscription<ReliableSendStatus> _sendStatusSubscription;
  int _logSeq = 0;
  Map<String, dynamic>? Function()? _serverMetadataProvider;
  ChatServiceControlHandler? _controlHandler;

  /// Подписывает chat-сервис на входящий поток надежного messaging-слоя.
  ChatService(
    this._messaging,
    this._eventBus, {
    PeerRelayDirectory? peerRelayDirectory,
    ServerUpdateParser serverUpdateParser = const ServerUpdateParser(),
  }) : _peerRelayDirectory = peerRelayDirectory,
       _serverUpdateParser = serverUpdateParser {
    _messaging.setIncomingHandler(_handleIncoming);
    _messaging.setInboundReadyProvider(() => _eventBus.hasAwaitableHandlers);
    _sendStatusSubscription = _messaging.onSendStatus.listen(_handleSendStatus);
  }

  void setServerMetadataProvider(
    Map<String, dynamic>? Function()? serverMetadataProvider,
  ) {
    _serverMetadataProvider = serverMetadataProvider;
  }

  void setControlHandler(ChatServiceControlHandler? handler) {
    _controlHandler = handler;
  }

  /// Унифицированная отправка chat payload:
  /// - `direct` target идет через personal reliable messaging path;
  /// - `group` target идет через relay group path с явными `recipients`.
  Future<ChatSendReceipt> sendPayload(
    String targetId, {
    ChatPayloadTargetKind targetKind = ChatPayloadTargetKind.direct,
    List<String>? recipients,
    required String text,
    String kind = 'text',
    String? messageId,
    String? fileName,
    String? mimeType,
    String? transferId,
    int? totalBytes,
    String? replyToMessageId,
    String? replyToSenderPeerId,
    String? replyToSenderLabel,
    String? replyToTextPreview,
    String? replyToKind,
    bool forcePlain = false,
    bool emitStatusEvent = true,
  }) async {
    final targetLabel = targetKind == ChatPayloadTargetKind.group
        ? 'group'
        : 'peer';
    if (!isGroupKeyDeliveryControl(kind)) {
      _log(
        'send target=$targetLabel:$targetId kind=$kind length=${text.length}',
      );
    }
    final message = ChatMessage(
      id: messageId ?? DateTime.now().microsecondsSinceEpoch.toString(),
      peerId: targetId,
      text: text,
      kind: kind,
      fileName: fileName,
      mimeType: mimeType,
      transferId: transferId,
      totalBytes: totalBytes,
      replyToMessageId: replyToMessageId,
      replyToSenderPeerId: replyToSenderPeerId,
      replyToSenderLabel: replyToSenderLabel,
      replyToTextPreview: replyToTextPreview,
      replyToKind: replyToKind,
    );

    if (emitStatusEvent) {
      _eventBus.emit(
        NetworkEvent(
          type: NetworkEventType.messageStatusChanged,
          payload: ChatMessageStatusUpdate(
            messageId: message.id,
            peerId: targetId,
            status: ChatMessageDeliveryStatus.sending,
          ),
        ),
      );
    }

    try {
      final payload = message.toJson();
      final servers = _serverMetadataProvider?.call();
      if (servers != null && servers.isNotEmpty) {
        payload['servers'] = servers;
      }
      final receipt = await _messaging.sendPayload(
        targetId,
        payload,
        targetKind: targetKind == ChatPayloadTargetKind.group
            ? MessagingTargetKind.group
            : MessagingTargetKind.direct,
        recipients: recipients,
        messageId: message.id,
        forcePlain: forcePlain,
      );
      return ChatSendReceipt(
        sent: receipt.sent,
        relayServers: receipt.relayServers,
        relayWriteReceipt: receipt.relayWriteReceipt,
      );
    } on RelayGroupMembershipRejected {
      rethrow;
    } catch (error) {
      // A quorum failure happens after the pending operation was committed.
      // Key recovery must see failures preparing or persisting the control.
      if ((kind == 'groupKey' ||
              kind == 'groupKeyAck' ||
              kind == 'groupKeyRequest' ||
              kind == 'groupMembers') &&
          error is! RelayWriteException) {
        rethrow;
      }
      return ChatSendReceipt.empty;
    }
  }

  Future<Uint8List> encryptDirectBytes(String peerId, Uint8List plainBytes) {
    return _messaging.encryptForPeer(peerId, plainBytes);
  }

  Future<Uint8List> decryptDirectBytes(
    String peerId,
    Uint8List encryptedBytes,
  ) {
    return _messaging.decryptFromPeer(peerId, encryptedBytes);
  }

  Future<void> discardPendingPayload({
    required ChatPayloadTargetKind targetKind,
    required String targetId,
    required String messageId,
  }) {
    return _messaging.discardPendingPayload(
      targetKind: targetKind == ChatPayloadTargetKind.group
          ? MessagingTargetKind.group
          : MessagingTargetKind.direct,
      targetId: targetId,
      messageId: messageId,
    );
  }

  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
    bool forcePlain = false,
  }) async {
    if (!isGroupKeyDeliveryControl(kind)) {
      _log(
        'send target=peer:$peerId kind=$kind text=${text.length} control=true',
      );
    }
    try {
      await sendPayload(
        peerId,
        text: text,
        kind: kind,
        messageId: ReliableOperationId.keyControlMessage(
          kind: kind,
          text: text,
        ),
        forcePlain: forcePlain,
        emitStatusEvent: false,
      );
    } catch (_) {
      if (kind == 'groupKey' ||
          kind == 'groupKeyAck' ||
          kind == 'groupKeyRequest' ||
          kind == 'groupMembers') {
        rethrow;
      }
      // ignore control send failure; no preview update needed
    }
  }

  Future<void> updateGroupMembers({
    required String groupId,
    required String ownerPeerId,
    required List<String> memberPeerIds,
    int? delegationVersion,
    List<String> adminPeerIds = const <String>[],
    String? memberAction,
    List<String> changedPeerIds = const <String>[],
    Map<String, dynamic>? adminDelegation,
    bool requireConfirmation = false,
  }) {
    return _messaging.updateGroupMembers(
      groupId: groupId,
      ownerPeerId: ownerPeerId,
      memberPeerIds: memberPeerIds,
      delegationVersion: delegationVersion,
      adminPeerIds: adminPeerIds,
      memberAction: memberAction,
      changedPeerIds: changedPeerIds,
      adminDelegation: adminDelegation,
      requireConfirmation: requireConfirmation,
    );
  }

  Future<String> uploadBlob({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) {
    return _messaging.storeBlob(
      scopeKind: scopeKind,
      targetId: targetId,
      fileName: fileName,
      mimeType: mimeType,
      bytes: bytes,
      blobId: blobId,
      onProgress: onProgress,
    );
  }

  Future<RelayBlobStoreReceipt> uploadBlobWithReceipt({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) => _messaging.storeBlobWithReceipt(
    scopeKind: scopeKind,
    targetId: targetId,
    fileName: fileName,
    mimeType: mimeType,
    bytes: bytes,
    blobId: blobId,
    onProgress: onProgress,
  );

  Future<RelayBlobDownload> downloadBlob(
    String blobId, {
    List<String>? relayServers,
    void Function({
      required int receivedBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) {
    return _messaging.fetchBlob(
      blobId,
      relayServers: relayServers,
      onProgress: onProgress,
    );
  }

  Future<void> sendFile(
    String peerId, {
    required String messageId,
    required String fileName,
    Uint8List? fileBytes,
    String? filePath,
    required int totalBytes,
    String? mimeType,
    String? replyToMessageId,
    String? replyToSenderPeerId,
    String? replyToSenderLabel,
    String? replyToTextPreview,
    String? replyToKind,
    required bool Function() isCancelled,
    required void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })
    onProgress,
  }) async {
    if (fileBytes == null && filePath == null) {
      throw ArgumentError('Either fileBytes or filePath must be provided');
    }

    _log(
      'sendFile peer=$peerId file=$fileName bytes=$totalBytes mode=direct-blob',
    );

    _eventBus.emit(
      NetworkEvent(
        type: NetworkEventType.messageStatusChanged,
        payload: ChatMessageStatusUpdate(
          messageId: messageId,
          peerId: peerId,
          status: ChatMessageDeliveryStatus.sending,
        ),
      ),
    );

    if (isCancelled()) {
      throw _FileTransferCancelledException();
    }

    Uint8List resolvedBytes;
    if (fileBytes != null) {
      resolvedBytes = fileBytes;
    } else {
      resolvedBytes = await readFileBytesInIsolate(filePath!);
    }

    final blobId = await _messaging.storeBlob(
      scopeKind: RelayBlobScopeKind.direct,
      targetId: peerId,
      fileName: fileName,
      mimeType: mimeType,
      bytes: resolvedBytes,
      blobId: 'blob:$messageId',
      onProgress: onProgress,
    );

    if (isCancelled()) {
      throw _FileTransferCancelledException();
    }

    final payload = <String, dynamic>{
      'type': 'direct_blob_ref',
      'v': 1,
      'peerId': _messaging.selfId,
      'counterpartyPeerId': peerId,
      'messageId': messageId,
      'contentKind': 'media',
      'fileName': fileName,
      'mimeType': mimeType,
      'fileSizeBytes': totalBytes,
      'blobId': blobId,
      'createdAt': DateTime.now().toIso8601String(),
    };

    await sendPayload(
      peerId,
      text: '__peerlink_direct_blob_ref_v1__:${jsonEncode(payload)}',
      messageId: messageId,
      replyToMessageId: replyToMessageId,
      replyToSenderPeerId: replyToSenderPeerId,
      replyToSenderLabel: replyToSenderLabel,
      replyToTextPreview: replyToTextPreview,
      replyToKind: replyToKind,
    );
  }

  /// Преобразует надежный envelope в ChatMessage и публикует его в event bus.
  Future<bool> _handleIncoming(ReliableMessageEnvelope envelope) async {
    final payload = envelope.payload;
    final sourcePeerId = envelope.fromPeerId;
    final groupId = envelope.groupId?.trim();
    final id = payload['id'];
    final text = payload['text'];
    _log(
      groupId != null && groupId.isNotEmpty
          ? 'recv target=$groupId from=$sourcePeerId id=$id'
          : 'recv target=peer:$sourcePeerId id=$id',
    );

    if (id is! String || text is! String) {
      throw const FormatException('Invalid chat payload fields');
    }

    final relayUpdate = _serverUpdateParser.parse(payload);
    if (relayUpdate != null && relayUpdate.relay.isNotEmpty) {
      unawaited(
        _peerRelayDirectory?.updateRelayServers(
              sourcePeerId,
              relayUpdate.relay,
              updatedAt: DateTime.now(),
            ) ??
            Future<void>.value(),
      );
    }

    final message = ChatMessage.fromReliableEnvelope(envelope);

    final controlHandler = _controlHandler;
    if (controlHandler != null) {
      final handled = await controlHandler(message);
      if (handled) {
        return true;
      }
    }

    return _eventBus.emitAndWait(
      NetworkEvent(type: NetworkEventType.messageReceived, payload: message),
    );
  }

  /// Освобождает подписки chat-сервиса.
  Future<void> dispose() async {
    _messaging.setIncomingHandler(null);
    _controlHandler = null;
    await _sendStatusSubscription.cancel();
  }

  void _log(String message) {
    AppFileLogger.log('[chat][${_logSeq++}] $message');
  }

  void _handleSendStatus(ReliableSendStatus status) {
    final mapped = switch (status.status) {
      ReliableSendState.sent => ChatMessageDeliveryStatus.sent,
      ReliableSendState.undelivered => ChatMessageDeliveryStatus.undelivered,
    };

    _eventBus.emit(
      NetworkEvent(
        type: NetworkEventType.messageStatusChanged,
        payload: ChatMessageStatusUpdate(
          messageId: status.messageId,
          peerId: status.peerId,
          status: mapped,
        ),
      ),
    );
  }
}

class _FileTransferCancelledException implements Exception {
  @override
  String toString() => 'File transfer cancelled';
}

enum ChatMessageDeliveryStatus { sending, sent, undelivered }

class ChatMessageStatusUpdate {
  final String messageId;
  final String peerId;
  final ChatMessageDeliveryStatus status;

  ChatMessageStatusUpdate({
    required this.messageId,
    required this.peerId,
    required this.status,
  });
}
