// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/moderation/application/access_policy_api.dart';
import 'package:peerlink/features/moderation/application/access_policy_models.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/profile/application/profile_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_account_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_direct_blob_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_group_control_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_group_content_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_inbound_classifier.dart';

class ChatInboundService {
  final InboundAccountPort facade;
  final String Function() localPeerIdProvider;
  final ApplicationStateBox settingsBox;
  final ProfileInboundHandler avatarService;
  final ChatInboundClassifier inboundClassifier;
  final AccessPolicyApi accessControl;
  late final ChatAccountInboundHandler _accountInboundHandler;
  final ChatGroupControlInboundHandler _groupControlInboundHandler =
      const ChatGroupControlInboundHandler();
  final ChatDirectBlobInboundHandler _directBlobInboundHandler =
      const ChatDirectBlobInboundHandler();
  final ChatGroupContentInboundHandler _groupContentInboundHandler =
      ChatGroupContentInboundHandler();

  ChatInboundService({
    required this.facade,
    required this.localPeerIdProvider,
    required this.settingsBox,
    required this.avatarService,
    required this.inboundClassifier,
    required this.accessControl,
  }) {
    _accountInboundHandler = ChatAccountInboundHandler(
      facade: facade,
      settingsBox: settingsBox,
    );
  }

  String _sourcePeerId(ChatMessage msg) =>
      _groupControlInboundHandler.sourcePeerId(msg);

  bool _dropIncomingForAccessControl(
    ChatMessage msg,
    IncomingChatDispatch dispatch,
  ) {
    final sourcePeerId = _sourcePeerId(msg);
    final type = switch (dispatch) {
      IncomingDirectBlobRefDispatch() => IncomingInteractionType.directMedia,
      IncomingMessageReceiptDispatch() =>
        IncomingInteractionType.messageReceipt,
      IncomingProfileAvatarDispatch() ||
      IncomingProfileAvatarRemoveDispatch() ||
      IncomingProfileAvatarQueryDispatch() ||
      IncomingProfileUsernameDispatch() => IncomingInteractionType.profile,
      IncomingGroupInviteDispatch(payload: final payload) =>
        payload.raw['adminDelegation'] is Map
            ? IncomingInteractionType.groupControl
            : IncomingInteractionType.groupInvite,
      IncomingGroupKeyDispatch() ||
      IncomingGroupKeyAckDispatch() ||
      IncomingGroupKeyRequestDispatch() ||
      IncomingGroupDeleteDispatch() ||
      IncomingGroupChatDeleteDispatch() ||
      IncomingGroupMembersDispatch() => IncomingInteractionType.groupControl,
      IncomingGroupMessageDispatch() ||
      IncomingGroupSecureDispatch() => IncomingInteractionType.groupContent,
      IncomingAccountPairRequestDispatch() ||
      IncomingAccountPairApprovalDispatch() ||
      IncomingAccountPairRejectionDispatch() ||
      IncomingAccountMembershipUpdateDispatch() =>
        IncomingInteractionType.accountPairing,
      IncomingDeleteDispatch() ||
      IncomingDisplayableDispatch() => IncomingInteractionType.directMessage,
      IncomingIgnoredDispatch() => IncomingInteractionType.directMessage,
    };
    final decision = accessControl.evaluateIncoming(
      peerId: sourcePeerId,
      type: type,
    );
    if (decision == IncomingInteractionDecision.allow) {
      return false;
    }
    developer.log(
      '[chat] incoming dropped reason=${decision.name} '
      'type=${type.name} from=$sourcePeerId target=${msg.peerId} id=${msg.id}',
      name: 'chat',
    );
    return true;
  }

  Future<void> handleIncomingMessage(
    ChatMessage msg, {
    bool deferRejected = false,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupInvitePayload? payload,
    )
    handleIncomingGroupInvite,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupKeyPayload? payload,
    )
    handleIncomingGroupKey,
    Future<void> Function(ChatMessage, IncomingGroupKeyAckDispatch)?
    handleIncomingGroupKeyAck,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupKeyRequestPayload? payload,
    )
    handleIncomingGroupKeyRequest,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupDeletePayload? payload,
    )
    handleIncomingGroupDelete,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupChatDeletePayload? payload,
    )
    handleIncomingGroupChatDelete,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupMembersPayload? payload,
    )
    handleIncomingGroupMembersUpdate,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupMessagePayload? payload,
    )
    handleIncomingGroupMessage,
    required Future<void> Function(
      ChatMessage msg,
      IncomingGroupSecurePayload? payload,
    )
    handleIncomingGroupSecureMessage,
    required Future<void> Function(
      ChatMessage msg,
      IncomingBlobRefPayload blobRef,
    )
    handleIncomingDirectBlobRef,
    required Future<void> Function(IncomingMessageReceiptPayload payload)
    handleIncomingMessageReceipt,
    required Future<bool> Function(String peerId, String messageId)
    removeMessageWithMediaCleanup,
    required Future<bool> Function(
      String peerId,
      String messageId,
      String authorPeerId,
    )
    removeMessageByAuthorWithMediaCleanup,
    required bool Function(String text) isGroupDeletePayload,
    required void Function(
      String peerId,
      ChatConnectionStatus status, {
      String? error,
    })
    setStatus,
    required Future<void> Function(String peerId, Message message)
    appendMessage,
    required int Function() unreadMessagesCount,
    required void Function(String peerId) notifyMessageUpdated,
    required void Function(ChatMessage msg) notifyNewMessage,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
  }) async {
    final dispatch = inboundClassifier.classifyIncomingMessage(msg);
    // Filter only direct display/media delivery. Group/account controls and
    // authored historical outgoing messages retain their existing workflows.
    if (dispatch is IncomingDisplayableDispatch ||
        dispatch is IncomingDirectBlobRefDispatch) {
      final local = localPeerIdProvider().trim();
      final peer = msg.peerId.trim();
      final sender = msg.senderPeerId?.trim();
      if (local.isEmpty) throw StateError('Local peer identity is not ready');
      if (peer.isEmpty || peer == local || sender == local) {
        developer.log(
          '[chat] direct inbound rejected: invalid local/remote identity',
          name: 'chat',
        );
        return;
      }
    }
    if (_dropIncomingForAccessControl(msg, dispatch)) {
      if (deferRejected) {
        throw const InboundStopped(InboundRunStatus.retryRequired);
      }
      return;
    }
    switch (dispatch) {
      case IncomingDeleteDispatch():
        if (msg.text.isNotEmpty) {
          if (isGroupDeletePayload(msg.text)) {
            await handleIncomingGroupDelete(msg, null);
            return;
          }
          final removed = await removeMessageByAuthorWithMediaCleanup(
            msg.peerId,
            msg.text,
            _sourcePeerId(msg),
          );
          if (!removed) {
            developer.log(
              '[chat] delete out-of-sync peer=${msg.peerId} messageId=${msg.text}',
              name: 'chat',
            );
          }
          notifyMessageUpdated(msg.peerId);
        }
        return;
      case IncomingProfileAvatarDispatch():
        await avatarService.handleIncomingAvatarAnnouncement(
          msg.peerId,
          msg.text,
        );
        return;
      case IncomingProfileAvatarRemoveDispatch():
        await avatarService.handleIncomingAvatarRemoval(msg.peerId, msg.text);
        return;
      case IncomingProfileAvatarQueryDispatch():
        await avatarService.handleIncomingAvatarQuery(msg.peerId, msg.text);
        return;
      case IncomingProfileUsernameDispatch():
        await avatarService.handleIncomingUsernameUpdate(msg.peerId, msg.text);
        return;
      case IncomingGroupInviteDispatch(payload: final payload):
        await handleIncomingGroupInvite(msg, payload);
        return;
      case IncomingGroupKeyDispatch(payload: final payload):
        await handleIncomingGroupKey(msg, payload);
        return;
      case IncomingGroupKeyRequestDispatch(payload: final payload):
        await handleIncomingGroupKeyRequest(msg, payload);
        return;
      case IncomingGroupKeyAckDispatch():
        await handleIncomingGroupKeyAck?.call(msg, dispatch);
        return;
      case IncomingGroupDeleteDispatch(payload: final payload):
        await handleIncomingGroupDelete(msg, payload);
        return;
      case IncomingGroupChatDeleteDispatch(payload: final payload):
        await handleIncomingGroupChatDelete(msg, payload);
        return;
      case IncomingGroupMembersDispatch(payload: final payload):
        await handleIncomingGroupMembersUpdate(msg, payload);
        return;
      case IncomingGroupMessageDispatch(payload: final payload):
        await handleIncomingGroupMessage(msg, payload);
        return;
      case IncomingGroupSecureDispatch(payload: final payload):
        await handleIncomingGroupSecureMessage(msg, payload);
        return;
      case IncomingDirectBlobRefDispatch(blobRef: final blobRef):
        await handleIncomingDirectBlobRef(msg, blobRef);
        return;
      case IncomingMessageReceiptDispatch(payload: final payload):
        await handleIncomingMessageReceipt(payload);
        return;
      case IncomingAccountPairRequestDispatch(payload: final payload):
        await _accountInboundHandler.handlePairRequest(msg, payload);
        return;
      case IncomingAccountPairApprovalDispatch(payload: final payload):
        await _accountInboundHandler.handlePairApproval(msg, payload);
        return;
      case IncomingAccountPairRejectionDispatch(payload: final payload):
        await _accountInboundHandler.handlePairRejection(msg, payload);
        return;
      case IncomingAccountMembershipUpdateDispatch(payload: final payload):
        await _accountInboundHandler.handleMembershipUpdate(msg, payload);
        return;
      case IncomingDisplayableDispatch():
        setStatus(msg.peerId, ChatConnectionStatus.connected);
        final message = Message(
          id: msg.id,
          peerId: msg.peerId,
          text: msg.text,
          senderPeerId: msg.peerId,
          incoming: true,
          timestamp: msg.sentAt,
          kind: msg.kind == 'file' ? MessageKind.file : MessageKind.text,
          fileName: msg.fileName,
          mimeType: msg.mimeType,
          fileDataBase64: msg.fileDataBase64,
          replyToMessageId: msg.replyToMessageId,
          replyToSenderPeerId: msg.replyToSenderPeerId,
          replyToSenderLabel: msg.replyToSenderLabel,
          replyToTextPreview: msg.replyToTextPreview,
          replyToKind: msg.replyToKind,
          status: MessageStatus.sent,
          isRead: false,
        );
        await appendMessage(msg.peerId, message);
        notifyMessageUpdated(msg.peerId);
        notifyNewMessage(msg);
        await showMessageNotification(
          fromPeerId: msg.peerId,
          message: msg.text,
          badgeCount: unreadMessagesCount(),
        ).catchError((error) {
          developer.log('notification error: $error', name: 'chat');
        });
        return;
      case IncomingIgnoredDispatch():
        developer.log(
          '[chat] ignored non-display message kind=${msg.kind} from=${msg.peerId} id=${msg.id}',
          name: 'chat',
        );
        return;
    }
  }

  Future<void> handleIncomingGroupInvite(
    ChatMessage msg, {
    required IncomingGroupInvitePayload? payload,
    required IncomingGroupInvitePayload? Function(String text) normalizePayload,
    required bool Function(String groupId) isGroupDeleted,
    required Future<void> Function(String groupId) restoreDeletedGroup,
    required Map<String, Chat> chats,
    required Future<void> Function(String peerId, Message message)
    appendMessage,
    required void Function(String peerId) notifyMessageUpdated,
    required String localPeerId,
    required Future<void> Function(Chat chat, String inviter) requestInviter,
  }) async {
    await _groupControlInboundHandler.handleInvite(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      isGroupDeleted: isGroupDeleted,
      restoreDeletedGroup: restoreDeletedGroup,
      chats: chats,
      appendMessage: appendMessage,
      notifyMessageUpdated: notifyMessageUpdated,
      localPeerId: localPeerId,
      requestInviter: requestInviter,
    );
  }

  Future<void> handleIncomingGroupKey(
    ChatMessage msg, {
    required IncomingGroupKeyPayload? payload,
    required IncomingGroupKeyPayload? Function(String text) normalizePayload,
    required bool Function(String groupId) isGroupDeleted,
    required Future<void> Function({
      required String groupId,
      required String groupKeyBase64,
      required int keyVersion,
    })
    applyIncomingGroupKey,
  }) async {
    await _groupControlInboundHandler.handleKey(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      isGroupDeleted: isGroupDeleted,
      applyIncomingGroupKey: applyIncomingGroupKey,
    );
  }

  Future<void> handleIncomingGroupDelete(
    ChatMessage msg, {
    required IncomingGroupDeletePayload? payload,
    required IncomingGroupDeletePayload? Function(String text) normalizePayload,
    required Future<bool> Function(
      String peerId,
      String messageId,
      String authorPeerId,
    )
    removeMessageByAuthorWithMediaCleanup,
    required void Function(String peerId) notifyMessageUpdated,
  }) async {
    await _groupControlInboundHandler.handleDelete(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      removeMessageByAuthorWithMediaCleanup:
          removeMessageByAuthorWithMediaCleanup,
      notifyMessageUpdated: notifyMessageUpdated,
    );
  }

  Future<void> handleIncomingGroupChatDelete(
    ChatMessage msg, {
    required IncomingGroupChatDeletePayload? payload,
    required IncomingGroupChatDeletePayload? Function(String text)
    normalizePayload,
    required String? Function(String groupId) knownGroupOwnerPeerId,
    required Future<void> Function(
      String peerId, {
      bool rememberDeletedGroup,
      String? deletedByPeerId,
    })
    deleteChatLocal,
  }) async {
    await _groupControlInboundHandler.handleChatDelete(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      knownGroupOwnerPeerId: knownGroupOwnerPeerId,
      deleteChatLocal: deleteChatLocal,
    );
  }

  Future<void> handleIncomingGroupSecureMessage(
    ChatMessage msg, {
    required IncomingGroupSecurePayload? payload,
    required IncomingGroupSecurePayload? Function(String text) normalizePayload,
    required bool Function(String groupId) isGroupDeleted,
    required bool Function(String groupId) shouldRestoreDeletedGroup,
    required Future<void> Function(String groupId) restoreDeletedGroup,
    required Future<String?> Function(String text) decryptGroupText,
    required Future<void> Function({
      required String groupId,
      required String sourcePeerId,
      required String messageId,
    })
    handleGroupSecureDecryptFailed,
    required Map<String, Chat> chats,
    required String localPeerId,
    required IncomingBlobRefPayload? Function(String text)
    decodeIncomingBlobRefPayload,
    required Future<void> Function(
      ChatMessage msg, {
      required String groupId,
      required Chat groupChat,
      required Chat? existingGroupChat,
      required IncomingBlobRefPayload blobRef,
      required String notificationSenderLabel,
    })
    handleIncomingGroupBlobRef,
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<void> Function(String peerId, Message message)
    appendMessage,
    required void Function(String peerId) notifyMessageUpdated,
    required void Function(ChatMessage msg) notifyNewMessage,
    required int Function() unreadMessagesCount,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
  }) async {
    await _groupContentInboundHandler.handleIncomingGroupSecureMessage(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      isGroupDeleted: isGroupDeleted,
      shouldRestoreDeletedGroup: shouldRestoreDeletedGroup,
      restoreDeletedGroup: restoreDeletedGroup,
      decryptGroupText: decryptGroupText,
      handleGroupSecureDecryptFailed: handleGroupSecureDecryptFailed,
      chats: chats,
      localPeerId: localPeerId,
      decodeIncomingBlobRefPayload: decodeIncomingBlobRefPayload,
      handleIncomingGroupBlobRef: handleIncomingGroupBlobRef,
      persistChatSummary: persistChatSummary,
      appendMessage: appendMessage,
      notifyMessageUpdated: notifyMessageUpdated,
      notifyNewMessage: notifyNewMessage,
      unreadMessagesCount: unreadMessagesCount,
      showMessageNotification: showMessageNotification,
    );
  }

  Future<void> handleIncomingGroupMessage(
    ChatMessage msg, {
    required IncomingGroupMessagePayload? payload,
    required IncomingGroupMessagePayload? Function(String text)
    normalizePayload,
    required bool Function(String groupId) isGroupDeleted,
    required Future<void> Function(String groupId) restoreDeletedGroup,
    required Map<String, Chat> chats,
    required String localPeerId,
    required IncomingBlobRefPayload? Function(String text)
    decodeIncomingBlobRefPayload,
    required Future<void> Function(
      ChatMessage msg, {
      required String groupId,
      required Chat groupChat,
      required Chat? existingGroupChat,
      required IncomingBlobRefPayload blobRef,
      required String notificationSenderLabel,
    })
    handleIncomingGroupBlobRef,
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<void> Function(String peerId, Message message)
    appendMessage,
    required void Function(String peerId) notifyMessageUpdated,
    required void Function(ChatMessage msg) notifyNewMessage,
    required int Function() unreadMessagesCount,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
  }) async {
    await _groupContentInboundHandler.handleIncomingGroupMessage(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      isGroupDeleted: isGroupDeleted,
      restoreDeletedGroup: restoreDeletedGroup,
      chats: chats,
      localPeerId: localPeerId,
      decodeIncomingBlobRefPayload: decodeIncomingBlobRefPayload,
      handleIncomingGroupBlobRef: handleIncomingGroupBlobRef,
      persistChatSummary: persistChatSummary,
      appendMessage: appendMessage,
      notifyMessageUpdated: notifyMessageUpdated,
      notifyNewMessage: notifyNewMessage,
      unreadMessagesCount: unreadMessagesCount,
      showMessageNotification: showMessageNotification,
    );
  }

  Future<void> handleIncomingGroupMembersUpdate(
    ChatMessage msg, {
    required IncomingGroupMembersPayload? payload,
    required IncomingGroupMembersPayload? Function(String text)
    normalizePayload,
    required bool Function(String groupId) isGroupDeleted,
    required Future<void> Function(String groupId) restoreDeletedGroup,
    required Map<String, Chat> chats,
    required String? Function(String groupId) knownGroupOwnerPeerId,
    required List<String> Function(String groupId) knownGroupAdminPeerIds,
    required String localPeerId,
    required Future<List<Map<String, dynamic>>> Function({
      required String groupId,
      required String ownerPeerId,
      required List<String> adminPeerIds,
      required int delegationVersion,
    })
    issueRelayGroupAdminDelegations,
    required Future<void> Function(Chat chat) publishAdminDelegations,
    required String Function({
      required Chat groupChat,
      required String action,
      required List<String> changedPeerIds,
    })
    encodeGroupMembersPayload,
    required Future<void> Function(
      String peerId, {
      required String kind,
      required String text,
    })
    sendControlMessage,
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<void> Function({
      required Chat groupChat,
      required Uint8List bytes,
      required String mimeType,
      required int updatedAtMs,
    })
    saveGroupAvatarBytes,
    required Future<RelayBlobDownload> Function(String blobId) downloadBlob,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List encryptedBytes,
    })
    decryptGroupBytes,
    required Future<void> Function(
      ChatMessage msg, {
      required IncomingGroupMembersPayload payload,
    })
    handleIncomingGroupLeave,
    required void Function(String peerId) notifyMessageUpdated,
    Future<void> Function(String, Set<String>, Set<String>, Object?)?
    admitRoster,
  }) async {
    await _groupContentInboundHandler.handleIncomingGroupMembersUpdate(
      msg,
      payload: payload,
      normalizePayload: normalizePayload,
      isGroupDeleted: isGroupDeleted,
      restoreDeletedGroup: restoreDeletedGroup,
      chats: chats,
      knownGroupOwnerPeerId: knownGroupOwnerPeerId,
      knownGroupAdminPeerIds: knownGroupAdminPeerIds,
      localPeerId: localPeerId,
      issueRelayGroupAdminDelegations: issueRelayGroupAdminDelegations,
      publishAdminDelegations: publishAdminDelegations,
      encodeGroupMembersPayload: encodeGroupMembersPayload,
      sendControlMessage: sendControlMessage,
      persistChatSummary: persistChatSummary,
      saveGroupAvatarBytes: saveGroupAvatarBytes,
      downloadBlob: downloadBlob,
      decryptGroupBytes: decryptGroupBytes,
      handleIncomingGroupLeave: handleIncomingGroupLeave,
      notifyMessageUpdated: notifyMessageUpdated,
      admitRoster: admitRoster,
    );
  }

  Future<void> handleIncomingGroupLeave(
    ChatMessage msg, {
    required IncomingGroupMembersPayload payload,
    required Map<String, Chat> chats,
    required String localPeerId,
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<void> Function(Chat chat) syncGroupMembershipWithRelay,
    required Future<void> Function(
      Chat chat, {
      required List<String> recipients,
    })
    rotateGroupKey,
    required Future<void> Function({
      required Chat groupChat,
      required List<String> recipients,
      required String action,
      required List<String> changedPeerIds,
    })
    broadcastGroupMembersUpdate,
    required void Function(String peerId) notifyMessageUpdated,
  }) async {
    await _groupContentInboundHandler.handleIncomingGroupLeave(
      msg,
      payload: payload,
      chats: chats,
      localPeerId: localPeerId,
      persistChatSummary: persistChatSummary,
      syncGroupMembershipWithRelay: syncGroupMembershipWithRelay,
      rotateGroupKey: rotateGroupKey,
      broadcastGroupMembersUpdate: broadcastGroupMembersUpdate,
      notifyMessageUpdated: notifyMessageUpdated,
    );
  }

  Future<void> handleIncomingGroupBlobRef(
    ChatMessage msg, {
    required String groupId,
    required Chat groupChat,
    required Chat? existingGroupChat,
    required IncomingBlobRefPayload blobRef,
    required String notificationSenderLabel,
    required String localPeerId,
    required Future<String?> Function({
      required String groupId,
      required String blobId,
      List<String>? relayServers,
      String? fallback,
    })
    restoreGroupBlobText,
    required Future<RelayBlobDownload> Function(String blobId) downloadBlob,
    required Future<Uint8List> Function({
      required String groupId,
      required Uint8List encryptedBytes,
    })
    decodeGroupBlobBytes,
    required Future<void> Function({
      required Chat groupChat,
      required Uint8List bytes,
      required String mimeType,
      required int updatedAtMs,
    })
    saveGroupAvatarBytes,
    required Future<void> Function(Chat chat) persistChatSummary,
    required String Function({
      required String groupId,
      required String messageId,
      required String blobId,
      List<String> blobRelayServers,
    })
    groupBlobTransferId,
    required Future<void> Function(String peerId, Message message)
    appendMessage,
    required void Function(String peerId) notifyMessageUpdated,
    required void Function(Message message, {required bool isGroup, bool force})
    restoreMediaInBackground,
    required void Function(ChatMessage msg) notifyNewMessage,
    required int Function() unreadMessagesCount,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
  }) async {
    await _groupContentInboundHandler.handleIncomingGroupBlobRef(
      msg,
      groupId: groupId,
      groupChat: groupChat,
      existingGroupChat: existingGroupChat,
      blobRef: blobRef,
      notificationSenderLabel: notificationSenderLabel,
      localPeerId: localPeerId,
      restoreGroupBlobText: restoreGroupBlobText,
      downloadBlob: downloadBlob,
      decodeGroupBlobBytes: decodeGroupBlobBytes,
      saveGroupAvatarBytes: saveGroupAvatarBytes,
      persistChatSummary: persistChatSummary,
      groupBlobTransferId: groupBlobTransferId,
      appendMessage: appendMessage,
      notifyMessageUpdated: notifyMessageUpdated,
      restoreMediaInBackground: restoreMediaInBackground,
      notifyNewMessage: notifyNewMessage,
      unreadMessagesCount: unreadMessagesCount,
      showMessageNotification: showMessageNotification,
    );
  }

  Future<void> handleIncomingDirectBlobRef(
    ChatMessage msg,
    IncomingBlobRefPayload blobRef, {
    required Future<void> Function(String peerId) ensureChatLoaded,
    required Chat Function(String peerId, {String? fallbackName}) ensureChat,
    required Future<void> Function(String peerId) persistLoadedChat,
    required String Function({
      required String peerId,
      required String messageId,
      required String blobId,
      List<String> blobRelayServers,
    })
    directBlobTransferId,
    required void Function(String peerId) notifyMessageUpdated,
    required bool Function(Message message) shouldAutoRestoreIncomingMedia,
    required String incomingRelayFetchStatus,
    required void Function(Message message, {required bool isGroup, bool force})
    restoreMediaInBackground,
    required Future<void> Function(Message message, Chat chat)
    sendDeliveredReceipt,
    required void Function(ChatMessage msg) notifyNewMessage,
    required int Function() unreadMessagesCount,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
  }) async {
    await _directBlobInboundHandler.handleIncomingDirectBlobRef(
      msg,
      blobRef,
      ensureChatLoaded: ensureChatLoaded,
      ensureChat: ensureChat,
      persistLoadedChat: persistLoadedChat,
      directBlobTransferId: directBlobTransferId,
      notifyMessageUpdated: notifyMessageUpdated,
      shouldAutoRestoreIncomingMedia: shouldAutoRestoreIncomingMedia,
      incomingRelayFetchStatus: incomingRelayFetchStatus,
      restoreMediaInBackground: restoreMediaInBackground,
      sendDeliveredReceipt: sendDeliveredReceipt,
      notifyNewMessage: notifyNewMessage,
      unreadMessagesCount: unreadMessagesCount,
      showMessageNotification: showMessageNotification,
    );
  }
}
