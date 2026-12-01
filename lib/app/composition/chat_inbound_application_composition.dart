// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/messaging/chat_service.dart';
import 'dart:typed_data';
import 'bounded_chat_notification_projection.dart';
import '../../features/notifications/application/notification_message_hint.dart';
import 'package:peerlink/core/relay/bounded_blob_download.dart';
import 'package:peerlink/features/chat/application/bounded_chat_media_restore.dart';
import 'package:peerlink/features/chat/application/bounded_group_text_restore.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/features/chat/application/bounded_group_runtime_adapter.dart';
import 'package:peerlink/features/chat/application/bounded_chat_inbound_admission.dart';
import 'package:peerlink/core/notification/notification_service.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/features/chat/application/chat_account_payload_decoder.dart';
import 'package:peerlink/features/chat/application/chat_direct_blob_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_inbound_application_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_classifier.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/chat/application/chat_group_inbound_coordinator.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_receipt_service.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/infrastructure/chat_inbound_state_adapter.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:peerlink/features/profile/application/profile_inbound_handler.dart';

class ChatInboundApplicationDependencies {
  const ChatInboundApplicationDependencies(
    this.service,
    this.inbound,
    this.groups,
    this.groupFlow,
    this.state,
    this.media,
  );
  final ChatInboundApplicationService service;
  final ChatInboundService inbound;
  final ChatGroupInboundCoordinator groups;
  final ChatGroupFlowService groupFlow;
  final ChatInboundStateAdapter state;
  final BoundedChatMediaRestore? media;

  /// Pass this callback to createBoundedInbound(drainMedia: ...). It also drains
  /// persisted deferred references on an empty/replayed batch after restart.
  Future<void> drainMedia(InboundExecution execution) =>
      state.drainMedia(execution, media);

  /// Local projection after durable handle, using Chat's validated state only.
  /// An unavailable label never falls back to a peer/group identifier.
  InboundNotification? notificationProjection() =>
      state.notificationProjection();

  Future<InboundNotification?> verifiedNotificationProjection({
    NotificationMessageHint? target,
    String? localPeerId,
  }) => BoundedChatNotificationProjection.create(
    state,
    target: target,
    localPeerId: localPeerId,
  ).project();

  /// Releases headless-only retained inbound state after its runtime stops.
  void dispose() => state.dispose();
}

/// One production assembly for foreground and background durable delivery.
class ChatInboundApplicationComposition {
  const ChatInboundApplicationComposition._();
  static ChatInboundApplicationDependencies create({
    void Function()? onDeliveryPending,
    void Function()? onAcknowledgementsPending,
    Future<void> Function(String, String)? confirmMemberLeave,
    String Function()? nextLocalMessageId,
    BoundedBlobDownloadPort? boundedBlobDownload,
    bool restoreAttachments = true,
    Future<Uint8List> Function(
      String peerId,
      Uint8List encryptedBytes,
      InboundExecution execution,
    )?
    decryptDirectBytes,
    InboundExecution? execution,
    required StorageService storage,
    required GroupFlowRuntimePort runtime,
    required InboundAccountPort account,
    required ProfileInboundHandler profile,
    Map<String, Chat>? chats,
    void Function(String peerId)? onMessageUpdated,
    void Function(ChatMessage message)? onNewMessage,
    void Function(Message message, {required bool isGroup, bool force})?
    restoreMedia,
    ChatSummaryStore summaryStore = const ChatDatabaseSummaryStore(),
    Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })?
    showMessageNotification,
  }) {
    runtime = execution == null
        ? runtime
        : BoundedGroupRuntimeAdapter(runtime, execution);
    // Bounded delivery projects after durable handling via its injected sink.
    showMessageNotification = execution == null
        ? showMessageNotification
        : ({
            required fromPeerId,
            required message,
            required badgeCount,
            chatId,
            messageId,
            senderPeerId,
            groupTitle,
          }) async {};
    restoreMedia = execution == null ? restoreMedia : null;
    final codec = ChatOutboundCodec(localPeerIdProvider: () => runtime.peerId);
    final keys = GroupKeyService.forSecretStateBox(storage.getGroupKeys());
    final summaries = ChatSummaryService(
      membershipChanged: (id, previous, members) async => keys.deliveryStore
          ?.expectRoster(id, members, previousMembers: previous),
      mediaPaths: storage.mediaPaths,
      summaryStore: summaryStore,
      settingsBox: storage.getSettings(),
      groupMetaBox: storage.getGroupMeta(),
      localPeerIdProvider: () => runtime.peerId,
    );
    final flow = ChatGroupFlowService(
      onDeliveryPending: onDeliveryPending,
      onAcknowledgementsPending: onAcknowledgementsPending,
      facade: runtime,
      groupKeyService: keys,
      outboundCodec: codec,
      readCurrentAuthority: summaries.readCurrentGroupAuthority,
      nextLocalMessageId:
          nextLocalMessageId ??
          () => DateTime.now().microsecondsSinceEpoch.toString(),
    );
    final crypto = GroupMessageCryptoService(
      onMissingBlobKey: execution != null
          ? null
          : (id, version) => flow.requestBlobKey(
              chats?[id] ?? summaries.knownGroupChat(id),
              version,
            ),
      groupKeyService: keys,
      securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
    );
    final state = ChatInboundStateAdapter(
      execution: execution,
      boundedGroupText: boundedBlobDownload == null || execution == null
          ? null
          : BoundedGroupTextRestore(
              download: boundedBlobDownload,
              storage: storage.boundedMedia,
              decrypt: (group, bytes) => crypto.decryptGroupBytes(
                groupId: group,
                encryptedBytes: bytes,
              ),
            ),
      storage: storage,
      runtime: runtime,
      summaries: summaries,
      keys: keys,
      crypto: crypto,
      chats: chats,
    );
    final classifier = ChatInboundClassifier(
      decodeGroupInvitePayload: codec.decodeGroupInvitePayload,
      decodeGroupKeyPayload: codec.decodeGroupKeyPayload,
      decodeGroupDeletePayload: codec.decodeGroupDeletePayload,
      decodeGroupChatDeletePayload: codec.decodeGroupChatDeletePayload,
      decodeGroupMembersPayload: codec.decodeGroupMembersPayload,
      decodeGroupMessagePayload: codec.decodeGroupMessagePayload,
      decodeGroupSecurePayloadRaw: codec.decodeGroupSecurePayloadRaw,
      decodeGroupKeyRequestPayload: codec.decodeGroupKeyRequestPayload,
      decodeDirectBlobRefPayload: codec.decodeDirectBlobRefPayload,
      decodeGroupBlobRefPayload: codec.decodeGroupBlobRefPayload,
      decodeMessageReceiptPayload: codec.decodeMessageReceiptPayload,
      decodeAccountPairRequestPayload:
          ChatAccountPayloadDecoder.decodePairRequest,
      decodeAccountPairApprovalPayload:
          ChatAccountPayloadDecoder.decodePairApproval,
      decodeAccountPairRejectionPayload:
          ChatAccountPayloadDecoder.decodePairRejection,
      decodeAccountMembershipUpdatePayload:
          ChatAccountPayloadDecoder.decodeMembershipUpdate,
    );
    final accessControl = PeerAccessControlService(
      settingsBox: storage.getSettings(),
      contactsRepository: ContactsRepository(storage: storage),
    );
    final inbound = ChatInboundService(
      facade: account,
      localPeerIdProvider: () => runtime.peerId,
      settingsBox: storage.getSettings(),
      avatarService: profile,
      inboundClassifier: classifier,
      accessControl: accessControl,
    );
    final receipts = ChatReceiptService(facade: runtime, outboundCodec: codec);
    final groups = ChatGroupInboundCoordinator(
      bounded: execution != null,
      confirmMemberLeave: confirmMemberLeave,
      showMessageNotification:
          showMessageNotification ??
          NotificationService.instance.showMessageNotification,
      facade: runtime,
      inboundService: inbound,
      inboundClassifier: classifier,
      chatSummaryService: summaries,
      groupFlowService: flow,
      groupKeyService: keys,
      outboundCodec: codec,
      chats: state.chats,
      isGroupDeleted: summaries.isGroupDeleted,
      restoreDeletedGroup: summaries.restoreDeletedGroup,
      persistChatSummary: summaries.persistChatSummary,
      appendMessage: state.appendMessage,
      removeMessageByAuthorWithMediaCleanup: (peer, id, author) =>
          state.removeMessage(peer, id, author),
      notifyMessageUpdated: onMessageUpdated ?? state.notifyMessageUpdated,
      notifyNewMessage: onNewMessage ?? state.notifyNewMessage,
      unreadMessagesCount: state.unreadMessagesCount,
      decryptGroupText: crypto.decryptGroupText,
      decryptGroupBytes: crypto.decryptGroupBytes,
      decodeGroupBlobBytes: crypto.decodeGroupBlobBytes,
      saveGroupAvatarBytes: state.saveGroupAvatarBytes,
      rotateGroupKey: flow.rotateGroupKey,
      syncGroupMembershipWithRelay: flow.syncGroupMembershipWithRelay,
      broadcastGroupMembersUpdate: flow.broadcastGroupMembersUpdate,
      deleteChatLocal: state.deleteChatLocal,
      restoreGroupBlobText: state.restoreGroupBlobText,
      restoreMediaInBackground: restoreMedia ?? state.restoreMediaInBackground,
    );
    final service = ChatInboundApplicationService(
      execution: execution,
      showMessageNotification:
          showMessageNotification ??
          NotificationService.instance.showMessageNotification,
      inboundService: inbound,
      prepare: state.initialize,
      prepareBounded: execution == null
          ? null
          : BoundedChatInboundAdmission(
              state: state,
              keys: keys,
              accessControl: inbound.accessControl,
              localPeerId: runtime.peerId,
              execution: execution,
              refreshPolicy: accessControl.refreshBoundedIncomingPolicy,
            ).prepare,
      finish: state.finishDelivery,
      ports: ChatInboundApplicationPorts(
        isGroupDeletePayload: (text) =>
            text.startsWith(ChatOutboundCodec.groupDeletePrefix),
        handleIncomingGroupInvite: groups.handleInvite,
        handleIncomingGroupKey: groups.handleKey,
        handleIncomingGroupKeyRequest: groups.handleKeyRequest,
        handleIncomingGroupKeyAck: groups.handleAck,
        handleIncomingGroupDelete: groups.handleDelete,
        handleIncomingGroupChatDelete: groups.handleChatDelete,
        handleIncomingGroupMembersUpdate: groups.handleMembersUpdate,
        handleIncomingGroupMessage: groups.handleMessage,
        handleIncomingGroupSecureMessage: groups.handleSecureMessage,
        handleIncomingDirectBlobRef: (message, ref) =>
            const ChatDirectBlobInboundHandler().handleIncomingDirectBlobRef(
              message,
              ref,
              ensureChatLoaded: state.ensureChatLoaded,
              ensureChat: state.ensureChat,
              persistLoadedChat: state.persistLoadedChat,
              directBlobTransferId: codec.directBlobTransferId,
              notifyMessageUpdated:
                  onMessageUpdated ?? state.notifyMessageUpdated,
              shouldAutoRestoreIncomingMedia: state.needsMediaRestore,
              incomingRelayFetchStatus:
                  RelayMediaTransferService.incomingFetchStatus,
              restoreMediaInBackground:
                  restoreMedia ?? state.restoreMediaInBackground,
              sendDeliveredReceipt: execution == null
                  ? receipts.sendDeliveredForMessage
                  : (message, chat) async {},
              notifyNewMessage: onNewMessage ?? state.notifyNewMessage,
              unreadMessagesCount: state.unreadMessagesCount,
              showMessageNotification:
                  showMessageNotification ??
                  NotificationService.instance.showMessageNotification,
            ),
        handleIncomingMessageReceipt: (receipt) =>
            receipts.applyIncomingReceipt(
              receipt,
              chats: state.chats,
              chatRepository: state.repository,
              execution: execution,
              notifyMessageUpdated:
                  onMessageUpdated ?? state.notifyMessageUpdated,
            ),
        removeMessageWithMediaCleanup: (peer, id) =>
            state.removeMessage(peer, id),
        removeMessageByAuthorWithMediaCleanup: (peer, id, author) =>
            state.removeMessage(peer, id, author),
        setStatus: (peer, status, {error}) => state.notifyMessageUpdated(peer),
        appendMessage: state.appendMessage,
        unreadMessagesCount: state.unreadMessagesCount,
        notifyMessageUpdated: onMessageUpdated ?? state.notifyMessageUpdated,
        notifyNewMessage: onNewMessage ?? state.notifyNewMessage,
      ),
    );
    final media =
        !restoreAttachments ||
            boundedBlobDownload == null ||
            decryptDirectBytes == null
        ? null
        : BoundedChatMediaRestore(
            download: boundedBlobDownload,
            recover: (message) =>
                storage.boundedMedia.recoverAuthenticatedMedia(
                  message.peerId,
                  message.id,
                  message.fileSizeBytes!,
                ),
            codec: codec,
            createStage: storage.boundedMedia.createEncryptedDownload,
            readStage: storage.boundedMedia.readEncryptedDownload,
            decryptDirect: decryptDirectBytes,
            decryptGroup: (group, bytes) =>
                crypto.decryptGroupBytes(groupId: group, encryptedBytes: bytes),
            save: (message, bytes) =>
                storage.boundedMedia.saveAuthenticatedBytes(
                  peerId: message.peerId,
                  messageId: message.id,
                  fileName: message.fileName ?? 'media',
                  bytes: bytes,
                ),
            publish: state.publishMedia,
            fail: state.failMedia,
            retries: RelayMediaRetryCoordinator(
              settingsBox: storage.getSettings(),
            ),
          );
    return ChatInboundApplicationDependencies(
      service,
      inbound,
      groups,
      flow,
      state,
      media,
    );
  }
}
