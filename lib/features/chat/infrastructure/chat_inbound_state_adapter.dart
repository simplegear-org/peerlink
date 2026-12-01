// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:typed_data';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';
import 'package:peerlink/features/chat/application/bounded_chat_media_restore.dart';
import 'package:peerlink/features/chat/application/bounded_group_text_restore.dart';
import 'package:peerlink/core/relay/bounded_blob_download.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/chat/application/bounded_chat_inbound_admission.dart';

/// Durable state shared by both inbound compositions. UI projections may use
/// the same chat map, but persistence and group lifetime belong to this adapter.
class ChatInboundStateAdapter implements BoundedChatLocalState {
  ChatInboundStateAdapter({
    this.execution,
    this.boundedGroupText,
    required this.storage,
    required this.runtime,
    required this.summaries,
    required this.keys,
    required this.crypto,
    Map<String, Chat>? chats,
    ChatMessageStore? messageStore,
  }) : chats = chats ?? <String, Chat>{} {
    repository = ChatRepository(
      storage: storage,
      ensureChat: ensureChat,
      persistChatSummary: summaries.persistChatSummary,
      isInitialUnreadAnchor: (message) => message.incoming && !message.isRead,
      messageStore: messageStore,
      summaryStore: summaries.summaryStore,
    );
  }
  final StorageService storage;
  final InboundExecution? execution;
  final BoundedGroupTextRestore? boundedGroupText;
  final InboundGroupRuntimePort runtime;
  final ChatSummaryService summaries;
  final GroupKeyService keys;
  final GroupMessageCryptoService crypto;
  final Map<String, Chat> chats;
  late final ChatRepository repository;
  Future<void>? _ready;
  String? lastChangedChat;
  ChatMessage? lastDeliveredMessage;
  static const maxStateBytes = 64 * 1024;
  static const maxGroupMembers = 256;
  String? _boundedMessageId;

  @override
  void beginMessage(String messageId) {
    execution!.check();
    chats.clear();
    lastDeliveredMessage = null;
    lastChangedChat = null;
    _boundedMessageId = messageId;
  }

  @override
  void selectMessageId(String messageId) => _boundedMessageId = messageId;

  @override
  bool isGroupDeleted(String groupId) => summaries.isGroupDeleted(groupId);

  @override
  Future<Message?> findMessage(String peerId, String messageId) =>
      repository.findBoundedMessage(peerId, messageId, maxStateBytes);

  @override
  Future<Chat?> selectChat(String peerId, {required bool group}) async {
    await _loadBoundedChat(peerId);
    final chat = chats[peerId];
    if (group) {
      await summaries.loadGroupMetaFor(peerId, maxMembers: maxGroupMembers);
      execution!.check();
      if (chat != null) summaries.applyGroupMeta(chat);
    }
    return chat;
  }

  Never _defer() => throw const InboundStopped(InboundRunStatus.retryRequired);
  Future<void> _loadBoundedChat(String peer) async {
    execution!.check();
    final store = summaries.summaryStore;
    if (store is! BoundedChatSummaryStore) _defer();
    final json = await (store as BoundedChatSummaryStore).getBounded(
      peer,
      maxStateBytes,
    );
    if (json != null) {
      final chat = Chat.fromJson(json);
      chat.messagesLoaded = false;
      chats[peer] = chat;
    }
    execution!.check();
  }

  InboundNotification? notificationProjection() {
    final message = lastDeliveredMessage;
    if (message == null) return null;
    final chat = chats[message.peerId];
    final name = chat?.name.trim();
    return InboundNotification(
      verifiedLabel: name == null || name.isEmpty || name == chat?.peerId
          ? null
          : name,
      type: message.kind == 'file'
          ? InboundMessageType.media
          : InboundMessageType.text,
    );
  }

  void checkNotificationExecution() => execution?.check();

  Future<({Message message, Chat? chat})?>
  readCommittedNotificationMessage() async {
    execution?.check();
    final delivered = lastDeliveredMessage;
    if (delivered == null) return null;
    final message = await repository.findBoundedMessage(
      delivered.peerId,
      delivered.id,
      maxStateBytes,
    );
    if (message == null || !message.incoming) return null;
    return (message: message, chat: chats[message.peerId]);
  }

  /// Exact bounded local read. No append, ledger claim, ACK or history scan.
  Future<({Message message, Chat? chat})?> readCommittedNotificationTarget({
    required String peerId,
    required String messageId,
    required bool group,
  }) async {
    execution!.check();
    if (group && summaries.isGroupDeleted(peerId)) {
      _diagnoseTargetUnavailable(
        DiagnosticCheckpoint.notificationTargetDeletedGroup,
        DiagnosticReason.permissionDenied,
      );
      return null;
    }
    final chat = await selectChat(peerId, group: group);
    final message = await repository.findBoundedDeliveredMessage(
      peerId,
      messageId,
      maxStateBytes,
      onUnavailable: (failure) => _diagnoseTargetUnavailable(
        switch (failure) {
          BoundedDeliveredMessageFailure.messageMissing =>
            DiagnosticCheckpoint.notificationTargetMessage,
          BoundedDeliveredMessageFailure.ledgerMissing =>
            DiagnosticCheckpoint.notificationTargetLedger,
          BoundedDeliveredMessageFailure.otherConversation =>
            DiagnosticCheckpoint.notificationTargetScope,
        },
        failure == BoundedDeliveredMessageFailure.otherConversation
            ? DiagnosticReason.inboundScopeMismatch
            : DiagnosticReason.notFound,
      ),
    );
    execution!.check();
    return message == null ? null : (message: message, chat: chat);
  }

  void _diagnoseTargetUnavailable(
    DiagnosticCheckpoint checkpoint,
    DiagnosticReason reason,
  ) {
    execution!.diagnostic.event(
      DiagnosticEventCode.notificationPresentation,
      DiagnosticComponent.chat,
      DiagnosticStage.read,
      DiagnosticResult.deferred,
      checkpoint: checkpoint,
      reason: reason,
    );
  }

  final List<({String peerId, String messageId})> _deferredMediaWrites = [];

  Future<void> drainMedia(
    InboundExecution execution,
    BoundedChatMediaRestore? media,
  ) async {
    if (media == null) return;
    await initialize();
    final retries = RelayMediaRetryCoordinator(
      settingsBox: storage.getSettings(),
    );
    for (final entry
        in retries.deferredEntries(execution.limits.maxMessages).toList()) {
      execution.check();
      chats.clear();
      await _loadBoundedChat(entry.peerId);
      await summaries.loadGroupMetaFor(
        entry.peerId,
        maxMembers: maxGroupMembers,
      );
      execution.check();
      final chat = chats[entry.peerId];
      if (chat != null) summaries.applyGroupMeta(chat);
      if (chat?.isGroup == true) await keys.loadCurrentKey(entry.peerId);
      final message = await repository.findBoundedMessage(
        entry.peerId,
        entry.messageId,
        maxStateBytes,
      );
      if (message == null) continue;
      final result = await media.restore(message, execution);
      switch (result.status) {
        case BoundedBlobStatus.cancelled:
          throw const InboundStopped(InboundRunStatus.cancelled);
        case BoundedBlobStatus.deadlineReached:
          throw const InboundStopped(InboundRunStatus.deadlineReached);
        case BoundedBlobStatus.storageUnavailable:
          throw const InboundStopped(InboundRunStatus.storageUnavailable);
        default:
          if (result.status != BoundedBlobStatus.complete) {
            execution.diagnose(InboundDiagnostic.mediaDeferred);
          }
          break;
      }
    }
  }

  Future<void> publishMedia(Message message, String path) async {
    await _replaceMediaMessage(
      message.peerId,
      message.id,
      (current) => Message.fromJson({
        ...current.toJson(),
        'localFilePath': path,
        'transferredBytes': message.fileSizeBytes,
        'sendProgress': 1.0,
        'transferStatus': RelayTransferStatus.incomingDownloadComplete,
      }),
    );
    notifyMessageUpdated(message.peerId);
  }

  Future<void> failMedia(Message message, String phase) async {
    await _replaceMediaMessage(
      message.peerId,
      message.id,
      (current) => Message.fromJson({
        ...current.toJson(),
        'transferStatus': phase == 'decrypt'
            ? RelayMediaTransferService.incomingDecryptErrorStatus
            : phase == 'publish'
            ? RelayMediaTransferService.incomingMessageUpdateErrorStatus
            : RelayMediaTransferService.incomingSaveErrorStatus,
      }),
    );
  }

  Future<void> _replaceMediaMessage(
    String peer,
    String id,
    Message Function(Message) transform,
  ) {
    if (execution == null) {
      return repository.replaceMessage(peer, id, transform);
    }
    execution!.check();
    return repository.replaceBoundedMessage(peer, id, maxStateBytes, transform);
  }

  Future<void> finishDelivery() async {
    execution?.check();
    final writes = List.of(_deferredMediaWrites);
    _deferredMediaWrites.clear();
    final retries = RelayMediaRetryCoordinator(
      settingsBox: storage.getSettings(),
    );
    for (final write in writes) {
      execution?.check();
      await retries.defer(peerId: write.peerId, messageId: write.messageId);
    }
    if (writes.isNotEmpty && execution?.limits.maxBlobBytes == 0) {
      execution?.diagnose(InboundDiagnostic.mediaDeferred);
    }
  }

  Future<void> initialize() => _ready ??= _initialize();
  Future<void> _initialize() async {
    execution?.check();
    if (execution != null) return;
    await keys.initialize();
    summaries.loadGroupMetaFromSettings();
    for (final json in await summaries.summaryStore.loadAll()) {
      execution?.check();
      final chat = chats.putIfAbsent(
        json['peerId'] as String,
        () => Chat.fromJson(json),
      );
      summaries.applyGroupMeta(chat);
      await summaries.restoreOwnDelegation(chat);
    }
  }

  Chat ensureChat(String peerId, {String? fallbackName}) => chats.putIfAbsent(
    peerId,
    () =>
        summaries.knownGroupChat(peerId) ??
        Chat(peerId: peerId, name: fallbackName ?? peerId),
  );
  Future<void> ensureChatLoaded(String peerId) async {
    final chat = ensureChat(peerId);
    if (chat.messagesLoaded) return;
    if (execution != null) {
      execution!.check();
      final id = _boundedMessageId;
      final message = id == null
          ? null
          : await repository.findBoundedMessage(peerId, id, maxStateBytes);
      chat.messages = [?message];
      chat.messagesLoaded = true;
      return;
    }
    chat.messages = await repository.readStoredMessages(peerId);
    chat.messagesLoaded = true;
  }

  Future<void> appendMessage(String peerId, Message message) async {
    execution?.check();
    if (execution != null) {
      await repository.appendBoundedMessage(peerId, message, maxStateBytes);
      execution!.check();
      return;
    }
    final chat = ensureChat(peerId);
    final stored = await repository.readStoredMessages(peerId);
    if (!stored.any((item) => item.id == message.id)) {
      execution?.check();
      await repository.upsertStoredMessages(peerId, [message]);
      stored.add(message);
    }
    repository.refreshSummaryFromMessages(chat, stored);
    execution?.check();
    await summaries.persistChatSummary(chat);
    if (chat.messagesLoaded &&
        !chat.messages.any((item) => item.id == message.id)) {
      chat.messages.add(message);
    }
  }

  Future<void> persistLoadedChat(String peerId) async {
    execution?.check();
    if (execution != null) {
      for (final message in ensureChat(peerId).messages) {
        execution!.check();
        await repository.appendBoundedMessage(peerId, message, maxStateBytes);
      }
      return;
    }
    await repository.persistLoadedChat(ensureChat(peerId));
  }

  Future<bool> removeMessage(
    String peerId,
    String messageId, [
    String? author,
  ]) async {
    final chat = ensureChat(peerId);
    final message = await repository.findMessage(
      peerId,
      messageId,
      loadedChat: chat,
    );
    if (message == null || (author != null && message.senderPeerId != author)) {
      return false;
    }
    final removed = await repository.removeMessage(
      peerId,
      messageId,
      loadedChat: chat,
    );
    if (removed) {
      await storage.deleteMediaFile(
        message.localFilePath,
        peerId: peerId,
        messageId: messageId,
      );
      await storage.deleteMediaFile(
        message.thumbnailPath,
        peerId: peerId,
        messageId: messageId,
      );
    }
    return removed;
  }

  int unreadMessagesCount() =>
      chats.values.fold(0, (sum, chat) => sum + chat.unreadCount);
  void notifyMessageUpdated(String peerId) => lastChangedChat = peerId;
  void notifyNewMessage(ChatMessage message) => lastDeliveredMessage = message;
  Future<void> deleteChatLocal(
    String peerId, {
    bool rememberDeletedGroup = false,
    String? deletedByPeerId,
  }) async {
    final chat = chats[peerId];
    if (rememberDeletedGroup) {
      await summaries.rememberDeletedGroup(
        peerId,
        deletedByPeerId: deletedByPeerId ?? runtime.peerId,
        chat: chat,
      );
    }
    await storage.deleteChatMessages(peerId);
    await summaries.summaryStore.delete(peerId);
    await keys.deleteGroupKeys(peerId);
    await storage.deletePeerMediaDirectory(peerId);
    chats.remove(peerId);
  }

  Future<void> saveGroupAvatarBytes({
    required Chat groupChat,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
  }) async {
    final previous = groupChat.avatarPath;
    final path = await storage.saveMediaBytes(
      peerId: groupChat.peerId,
      messageId: 'group-avatar:$updatedAtMs',
      fileName: mimeType == 'image/png' ? 'avatar.png' : 'avatar.jpg',
      bytes: bytes,
    );
    groupChat.avatarPath = path;
    await summaries.persistChatSummary(groupChat);
    if (previous != path) await storage.deleteMediaFile(previous);
  }

  Future<String?> restoreGroupBlobText({
    required String groupId,
    required String blobId,
    List<String>? relayServers,
    String? fallback,
  }) async {
    final context = execution;
    if (context != null && boundedGroupText != null) {
      return boundedGroupText!.restore(
        groupId: groupId,
        blobId: blobId,
        relayServers: relayServers,
        execution: context,
      );
    }
    final blob = await runtime.downloadBlob(blobId, relayServers: relayServers);
    if (blob.isNotFound) throw StateError('Group text blob unavailable');
    final bytes = await crypto.decodeGroupBlobBytes(
      groupId: groupId,
      encryptedBytes: blob.payload,
    );
    return utf8.decode(bytes);
  }

  /// The metadata is already durable. Defer byte restoration to the normal
  /// resumable media queue; a background wake never owns an unbounded download.
  void restoreMediaInBackground(
    Message message, {
    required bool isGroup,
    bool force = false,
  }) {
    if (needsMediaRestore(message)) {
      _deferredMediaWrites.add((peerId: message.peerId, messageId: message.id));
    }
  }

  bool needsMediaRestore(Message message) =>
      message.incoming &&
      message.kind == MessageKind.file &&
      (message.localFilePath ?? '').isEmpty &&
      (message.transferId ?? '').isNotEmpty;

  /// This adapter owns no external handles, but a headless runtime must not
  /// retain loaded chat and deferred-media state after its idle disposal.
  void dispose() {
    chats.clear();
    _deferredMediaWrites.clear();
    lastChangedChat = null;
    lastDeliveredMessage = null;
    _ready = null;
  }
}
