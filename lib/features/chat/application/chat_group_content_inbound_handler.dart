// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:peerlink/core/messaging/reliable_delivery_exception.dart';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/group_admin_delegation_validator.dart';
import 'package:peerlink/features/chat/application/chat_group_control_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';

class ChatGroupContentInboundHandler {
  String sourcePeerId(ChatMessage msg) =>
      const ChatGroupControlInboundHandler().sourcePeerId(msg);

  void logGroupFlow(String message) =>
      const ChatGroupControlInboundHandler().logGroupFlow(message);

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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    final sourcePeerId = this.sourcePeerId(msg);
    logGroupFlow(
      'secure start source=$sourcePeerId target=${msg.peerId} id=${msg.id}',
    );
    if (resolvedPayload == null) {
      logGroupFlow(
        'group secure drop: classifier returned null source=$sourcePeerId id=${msg.id}',
      );
      return;
    }
    final groupId = resolvedPayload.groupId;
    if (groupId.isEmpty) {
      logGroupFlow('group secure drop: empty groupId source=$sourcePeerId');
      return;
    }
    if (isGroupDeleted(groupId)) {
      if (!shouldRestoreDeletedGroup(groupId)) {
        logGroupFlow(
          'group secure message drop: group is deleted group=$groupId from=$sourcePeerId',
        );
        return;
      }
      await restoreDeletedGroup(groupId);
    }
    String? clearText;
    try {
      clearText = await decryptGroupText(msg.text);
    } on SecretBoxAuthenticationError {
      clearText = null;
    }
    if (clearText == null || clearText.isEmpty) {
      logGroupFlow(
        'group secure message drop: decrypt failed group=$groupId from=$sourcePeerId',
      );
      await handleGroupSecureDecryptFailed(
        groupId: groupId,
        sourcePeerId: sourcePeerId,
        messageId: msg.id,
      );
      throw GroupInboundDeferredException(
        'group secure decrypt failed group=$groupId messageId=${msg.id}',
      );
    }
    logGroupFlow(
      'group secure decrypted group=$groupId source=$sourcePeerId textLen=${clearText.length}',
    );

    final existingChat = chats[groupId];
    final chat =
        existingChat ??
        Chat(
          peerId: groupId,
          name: groupId,
          isGroup: true,
          memberPeerIds: <String>[localPeerId, sourcePeerId],
          ownerPeerId: sourcePeerId,
          messagesLoaded: true,
          hasMoreMessages: false,
        );
    chat.isGroup = true;
    chats[groupId] = chat;

    if (existingChat != null) {
      if (!chat.memberPeerIds.contains(localPeerId)) {
        logGroupFlow(
          'group secure message drop: self is not a member group=$groupId',
        );
        return;
      }
      if (!chat.memberPeerIds.contains(sourcePeerId)) {
        logGroupFlow(
          'group secure message drop: sender is not a member group=$groupId sender=$sourcePeerId',
        );
        return;
      }
    }
    final groupName = chat.name;
    await persistChatSummary(chat);
    final blobRef = decodeIncomingBlobRefPayload(clearText);
    if (blobRef != null && blobRef.isGroup) {
      logGroupFlow(
        'group secure blob-ref group=$groupId source=$sourcePeerId blob=${blobRef.blobId}',
      );
      await handleIncomingGroupBlobRef(
        msg,
        groupId: groupId,
        groupChat: chat,
        existingGroupChat: existingChat,
        blobRef: blobRef,
        notificationSenderLabel: groupName,
      );
      return;
    }

    final incoming = Message(
      id: msg.id,
      peerId: groupId,
      text: clearText,
      senderPeerId: sourcePeerId,
      incoming: true,
      timestamp: msg.sentAt,
      replyToMessageId: msg.replyToMessageId,
      replyToSenderPeerId: msg.replyToSenderPeerId,
      replyToSenderLabel: msg.replyToSenderLabel,
      replyToTextPreview: msg.replyToTextPreview,
      replyToKind: msg.replyToKind,
      status: MessageStatus.sent,
      isRead: false,
    );
    await appendMessage(groupId, incoming);
    logGroupFlow(
      'group secure appended group=$groupId source=$sourcePeerId messageId=${incoming.id}',
    );
    notifyMessageUpdated(groupId);
    notifyNewMessage(ChatMessage(id: msg.id, peerId: groupId, text: clearText));
    final notificationText = clearText;
    await AppFileLogger.context
        .trace(
          DiagnosticEventCode.chatNotificationDispatch,
          DiagnosticComponent.chat,
          DiagnosticStage.notification,
          () => showMessageNotification(
            fromPeerId: groupName,
            message: notificationText,
            chatId: groupId,
            messageId: msg.id,
            senderPeerId: sourcePeerId,
            groupTitle: groupName,
            badgeCount: unreadMessagesCount(),
          ),
        )
        .catchError((Object _) {
          // The trace records the sanitized failure; durable delivery stays valid.
        });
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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    final sourcePeerId = this.sourcePeerId(msg);
    logGroupFlow(
      'message start source=$sourcePeerId target=${msg.peerId} id=${msg.id}',
    );
    if (resolvedPayload == null) {
      logGroupFlow(
        'group message drop: invalid payload from=$sourcePeerId id=${msg.id}',
      );
      return;
    }
    final groupId = resolvedPayload.groupId;
    final groupMessageId = resolvedPayload.groupMessageId;
    final text = resolvedPayload.text;
    final groupName = resolvedPayload.groupName;
    if (groupId.isEmpty || groupMessageId.isEmpty || text.isEmpty) {
      logGroupFlow(
        'group message drop: missing fields from=$sourcePeerId id=${msg.id}',
      );
      return;
    }
    final members = <String>{...resolvedPayload.memberPeerIds};
    members.add(sourcePeerId);
    members.add(localPeerId);
    final ownerPeerId = resolvedPayload.ownerPeerId;
    final resolvedOwner = (ownerPeerId != null && ownerPeerId.isNotEmpty)
        ? ownerPeerId
        : sourcePeerId;
    if (isGroupDeleted(groupId)) {
      if (resolvedOwner != localPeerId) {
        logGroupFlow(
          'group message drop: group is deleted group=$groupId from=$sourcePeerId',
        );
        return;
      }
      await restoreDeletedGroup(groupId);
    }
    final existing = chats[groupId];
    final chat =
        existing ??
        Chat(
          peerId: groupId,
          name: groupName.isNotEmpty ? groupName : groupId,
          isGroup: true,
          memberPeerIds: members.toList(growable: false),
          ownerPeerId: resolvedOwner,
          messagesLoaded: true,
          hasMoreMessages: false,
        );
    chat.isGroup = true;
    if (groupName.isNotEmpty) {
      chat.name = groupName;
    }
    if (existing == null) {
      chat.memberPeerIds = members.toList(growable: false);
      chat.ownerPeerId = resolvedOwner;
    } else if ((chat.ownerPeerId == null || chat.ownerPeerId!.isEmpty) &&
        resolvedOwner.isNotEmpty) {
      chat.ownerPeerId = resolvedOwner;
    }
    chats[groupId] = chat;
    await persistChatSummary(chat);

    if (!chat.memberPeerIds.contains(localPeerId)) {
      logGroupFlow('group message drop: self is not a member group=$groupId');
      return;
    }
    if (!chat.memberPeerIds.contains(sourcePeerId)) {
      logGroupFlow(
        'group message drop: sender is not a member group=$groupId sender=$sourcePeerId',
      );
      return;
    }

    final blobRef = decodeIncomingBlobRefPayload(text);
    if (blobRef != null && blobRef.isGroup) {
      logGroupFlow(
        'group message blob-ref group=$groupId source=$sourcePeerId blob=${blobRef.blobId} content=${blobRef.contentKind}',
      );
      await handleIncomingGroupBlobRef(
        msg,
        groupId: groupId,
        groupChat: chat,
        existingGroupChat: existing,
        blobRef: blobRef,
        notificationSenderLabel: groupName.isNotEmpty ? groupName : chat.name,
      );
      return;
    }

    final incoming = Message(
      id: groupMessageId,
      peerId: groupId,
      text: text,
      senderPeerId: sourcePeerId,
      incoming: true,
      timestamp: msg.sentAt,
      replyToMessageId: msg.replyToMessageId,
      replyToSenderPeerId: msg.replyToSenderPeerId,
      replyToSenderLabel: msg.replyToSenderLabel,
      replyToTextPreview: msg.replyToTextPreview,
      replyToKind: msg.replyToKind,
      status: MessageStatus.sent,
      isRead: false,
    );
    await appendMessage(groupId, incoming);
    logGroupFlow(
      'group message appended group=$groupId source=$sourcePeerId messageId=${incoming.id}',
    );
    notifyMessageUpdated(groupId);
    notifyNewMessage(ChatMessage(id: msg.id, peerId: groupId, text: text));
    await AppFileLogger.context
        .trace(
          DiagnosticEventCode.chatNotificationDispatch,
          DiagnosticComponent.chat,
          DiagnosticStage.notification,
          () => showMessageNotification(
            fromPeerId: groupName.isNotEmpty ? groupName : groupId,
            message: text,
            chatId: groupId,
            messageId: incoming.id,
            senderPeerId: sourcePeerId,
            groupTitle: groupName.isNotEmpty ? groupName : chat.name,
            badgeCount: unreadMessagesCount(),
          ),
        )
        .catchError((Object _) {
          // The trace records the sanitized failure; durable delivery stays valid.
        });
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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    final sourcePeerId = this.sourcePeerId(msg);
    if (resolvedPayload == null) {
      developer.log(
        'group members drop: invalid payload from=$sourcePeerId id=${msg.id}',
        name: 'chat',
      );
      return;
    }
    final groupId = resolvedPayload.groupId;
    final groupName = resolvedPayload.groupName;
    final ownerPeerId = resolvedPayload.ownerPeerId;
    final action = resolvedPayload.action;
    if (groupId.isEmpty) {
      return;
    }
    if (action == 'check_self' || action == 'self_absent') {
      final chat = chats[groupId];
      final nonce = resolvedPayload.raw['nonce'];
      if (msg.kind != 'groupMembers' ||
          msg.senderPeerId != sourcePeerId ||
          msg.peerId != sourcePeerId ||
          chat == null ||
          !chat.isGroup ||
          isGroupDeleted(groupId) ||
          ownerPeerId != chat.ownerPeerId ||
          sourcePeerId.isEmpty ||
          nonce is! String ||
          !RegExp(
            r'^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$',
          ).hasMatch(nonce)) {
        return;
      }
      if (action == 'check_self') {
        if (!chat.isOwner(localPeerId) ||
            chat.memberPeerIds.contains(sourcePeerId)) {
          return;
        }
        await sendControlMessage(
          sourcePeerId,
          kind: 'groupMembers',
          text: ChatOutboundCodec.encodeMembershipCheck(
            groupId: groupId,
            ownerPeerId: localPeerId,
            nonce: nonce,
            absent: true,
          ),
        );
        return;
      }
      final pending = chat.membershipCheck;
      if (!chat.isOwner(sourcePeerId) ||
          pending == null ||
          pending.nonce != nonce ||
          !identical(pending.members, chat.memberPeerIds) ||
          !DateTime.now().isBefore(pending.expires)) {
        return;
      }
      final membersBefore = chat.memberPeerIds;
      final adminsBefore = chat.adminPeerIds;
      final delegationsBefore = chat.adminDelegations;
      chat.memberPeerIds = membersBefore
          .where((id) => id != localPeerId)
          .toList();
      chat.adminPeerIds = adminsBefore
          .where((id) => id != localPeerId)
          .toList();
      chat.adminDelegations = {...delegationsBefore}..remove(localPeerId);
      try {
        await AppFileLogger.context.trace(
          DiagnosticEventCode.chatInboundAdmission,
          DiagnosticComponent.chat,
          DiagnosticStage.persist,
          () => persistChatSummary(chat),
          checkpoint: DiagnosticCheckpoint.chatControlGroupMembers,
          reason: (_) => DiagnosticReason.groupSenderNotMember,
        );
      } catch (_) {
        chat.memberPeerIds = membersBefore;
        chat.adminPeerIds = adminsBefore;
        chat.adminDelegations = delegationsBefore;
        rethrow;
      }
      chat.membershipCheck = null;
      notifyMessageUpdated(groupId);
      return;
    }
    Future<void> confirmInviter(Chat chat, String peer, String inviter) =>
        sendControlMessage(
          peer,
          kind: 'groupMembers',
          text: encodeGroupMembersPayload(
            groupChat: chat,
            action: 'confirm_inviter',
            changedPeerIds: [inviter],
          ),
        );
    final direct =
        msg.kind == 'groupMembers' &&
        msg.senderPeerId == sourcePeerId &&
        msg.peerId == sourcePeerId;
    if (action == 'request_inviter') {
      final chat = chats[groupId];
      if (direct &&
          chat != null &&
          !isGroupDeleted(groupId) &&
          chat.isOwner(localPeerId) &&
          ownerPeerId == localPeerId &&
          chat.memberPeerIds.contains(sourcePeerId) &&
          resolvedPayload.changedPeerIds.length == 1) {
        final inviter = resolvedPayload.changedPeerIds.single;
        if (chat.canManageParticipants(inviter)) {
          await confirmInviter(chat, sourcePeerId, inviter);
        }
      }
      return;
    }
    if (action == 'confirm_inviter' &&
        (!direct || resolvedPayload.raw['delegationVersion'] is! int)) {
      return;
    }
    if (action == 'delegation_request') {
      final existingChat = chats[groupId];
      final requesterPeerId = sourcePeerId.trim();
      if (!direct ||
          existingChat == null ||
          !existingChat.isGroup ||
          !existingChat.isOwner(localPeerId) ||
          requesterPeerId.isEmpty ||
          !existingChat.memberPeerIds.contains(requesterPeerId) ||
          !existingChat.adminPeerIds.contains(requesterPeerId)) {
        developer.log(
          'group admin delegation request drop group=$groupId '
          'requester=$requesterPeerId reason=unauthorized',
          name: 'chat',
        );
        return;
      }
      final delegations = await issueRelayGroupAdminDelegations(
        groupId: groupId,
        ownerPeerId: localPeerId,
        adminPeerIds: existingChat.adminPeerIds,
        delegationVersion: existingChat.delegationVersion,
      );
      await AppFileLogger.context.trace(
        DiagnosticEventCode.groupMembershipChange,
        DiagnosticComponent.chat,
        DiagnosticStage.recovery,
        () => publishAdminDelegations(existingChat),
        checkpoint: DiagnosticCheckpoint.groupDelegationRequest,
      );
      existingChat.adminDelegations = <String, Map<String, dynamic>>{
        for (final token in delegations)
          if (token['adminPeerId'] is String)
            token['adminPeerId'] as String: token,
      };
      await persistChatSummary(existingChat);
      final responsePayload = encodeGroupMembersPayload(
        groupChat: existingChat,
        action: 'delegation_response',
        changedPeerIds: <String>[requesterPeerId],
      );
      await sendControlMessage(
        requesterPeerId,
        kind: 'groupMembers',
        text: responsePayload,
      );
      developer.log(
        'group admin delegation request answered group=$groupId '
        'requester=$requesterPeerId version=${existingChat.delegationVersion}',
        name: 'chat',
      );
      return;
    }
    if (action == 'leave') {
      await handleIncomingGroupLeave(msg, payload: resolvedPayload);
      return;
    }

    final knownOwnerPeerId = knownGroupOwnerPeerId(groupId)?.trim();
    final isMembershipMutation =
        action == 'add' ||
        action == 'remove' ||
        action == 'group_remove_member';
    final isRoleMutation =
        action == 'set_admin' ||
        action == 'confirm_inviter' ||
        action == 'remove_admin' ||
        action == 'delegation_response';
    final knownAdmins = knownGroupAdminPeerIds(
      groupId,
    ).map((id) => id.trim()).toSet();
    final senderIsOwner =
        sourcePeerId.isNotEmpty && sourcePeerId == knownOwnerPeerId;
    final senderIsAdmin = knownAdmins.contains(sourcePeerId);
    if ((isRoleMutation && !senderIsOwner) ||
        (isMembershipMutation && !senderIsOwner && !senderIsAdmin) ||
        (knownOwnerPeerId == null || knownOwnerPeerId.isEmpty)) {
      developer.log(
        'group members drop: sender is not known owner '
        'group=$groupId sender=$sourcePeerId action=$action',
        name: 'chat',
      );
      return;
    }
    if ((isMembershipMutation || isRoleMutation) &&
        ownerPeerId.isNotEmpty &&
        ownerPeerId != knownOwnerPeerId) {
      developer.log(
        'group members drop: owner metadata conflicts with known owner '
        'group=$groupId sender=$sourcePeerId',
        name: 'chat',
      );
      return;
    }
    if (isGroupDeleted(groupId)) {
      if (knownOwnerPeerId != localPeerId) {
        developer.log(
          'group members drop: group is deleted group=$groupId from=$sourcePeerId',
          name: 'chat',
        );
        return;
      }
      await restoreDeletedGroup(groupId);
    }

    final existingChat = chats[groupId];
    if (!isMembershipMutation && existingChat == null) {
      developer.log(
        'group members drop: unknown group control group=$groupId '
        'from=$sourcePeerId action=$action',
        name: 'chat',
      );
      return;
    }
    final payloadMembers = resolvedPayload.memberPeerIds
        .map((peerId) => peerId.trim())
        .where((peerId) => peerId.isNotEmpty)
        .toSet();
    if (isMembershipMutation &&
        (payloadMembers.isEmpty ||
            !payloadMembers.contains(knownOwnerPeerId))) {
      developer.log(
        'group members drop: incomplete mutation group=$groupId '
        'sender=$sourcePeerId action=$action',
        name: 'chat',
      );
      return;
    }

    final rawRoleVersion = resolvedPayload.raw['delegationVersion'];
    final roleVersion = rawRoleVersion is int
        ? rawRoleVersion
        : int.tryParse('$rawRoleVersion');
    if (isRoleMutation &&
        existingChat != null &&
        (roleVersion ?? 0) < existingChat.delegationVersion) {
      return;
    }
    final members = isMembershipMutation
        ? payloadMembers
        : <String>{...existingChat!.memberPeerIds};
    if (isMembershipMutation && sourcePeerId.isNotEmpty) {
      members.add(sourcePeerId);
    }
    if (isMembershipMutation && !members.contains(knownOwnerPeerId)) {
      developer.log(
        'group members drop: mutation removes owner group=$groupId sender=$sourcePeerId',
        name: 'chat',
      );
      return;
    }
    if (isMembershipMutation && !senderIsOwner) {
      if (existingChat == null) return;
      final currentMembers = existingChat.memberPeerIds.toSet();
      final removed = currentMembers.difference(members);
      if (removed.any(knownAdmins.contains)) {
        developer.log(
          'group members drop: admin cannot remove administrator group=$groupId sender=$sourcePeerId',
          name: 'chat',
        );
        return;
      }
    }
    if (isMembershipMutation) {
      await admitRoster?.call(
        groupId,
        existingChat?.memberPeerIds.toSet() ?? const <String>{},
        members,
        resolvedPayload.raw['membershipKeyVersion'],
      );
    }
    final chat =
        existingChat ??
        Chat(
          peerId: groupId,
          name: groupName.isNotEmpty ? groupName : groupId,
          isGroup: true,
          memberPeerIds: members.toList(growable: false),
          ownerPeerId: knownOwnerPeerId,
          messagesLoaded: true,
          hasMoreMessages: false,
        );
    chat.isGroup = true;
    if (groupName.isNotEmpty) {
      chat.name = groupName;
    }
    if (isMembershipMutation) {
      chat.memberPeerIds = members.toList(growable: false);
    }
    if (isMembershipMutation || isRoleMutation) {
      final memberSet = chat.memberPeerIds.toSet();
      final owner = knownOwnerPeerId.trim();
      final admins =
          (isRoleMutation ? resolvedPayload.adminPeerIds : chat.adminPeerIds)
              .map((peerId) => peerId.trim())
              .where(
                (peerId) =>
                    peerId.isNotEmpty &&
                    peerId != owner &&
                    memberSet.contains(peerId),
              )
              .toSet()
              .toList(growable: false)
            ..sort();
      if (isRoleMutation &&
          (roleVersion ?? 0) == chat.delegationVersion &&
          chat.delegationVersion > 0 &&
          (admins.length != chat.adminPeerIds.length ||
              !admins.toSet().containsAll(chat.adminPeerIds))) {
        return;
      }
      chat.adminPeerIds = admins;
      if (isRoleMutation) {
        final version = roleVersion;
        final rawDelegations = resolvedPayload.raw['adminDelegations'];
        if (version != null && version > chat.delegationVersion) {
          chat.delegationVersion = version;
          chat.adminDelegations = <String, Map<String, dynamic>>{};
        }
        // Push may advance the version before the reliable owner control
        // carrying this device's delegation arrives. A same-version control
        // from the known owner may fill the gap. A direct renewal can also
        // replace an expired token with a longer-lived signed capability.
        if (version != null &&
            version == chat.delegationVersion &&
            chat.isAdmin(localPeerId) &&
            rawDelegations is Map) {
          final localToken = rawDelegations[localPeerId];
          final previous = chat.adminDelegations[localPeerId];
          final previousExpiry = previous?['expiresAtMs'];
          final nextExpiry = localToken is Map
              ? localToken['expiresAtMs']
              : null;
          if ((previous == null ||
                  (action == 'delegation_response' &&
                      direct &&
                      nextExpiry is int &&
                      (previousExpiry is! int ||
                          nextExpiry > previousExpiry))) &&
              await _isExpectedLocalAdminDelegation(
                localToken,
                groupId: groupId,
                localPeerId: localPeerId,
                delegationVersion: version,
              )) {
            chat.adminDelegations[localPeerId] = Map<String, dynamic>.from(
              localToken as Map,
            );
          }
        }
      }
    }
    if ((chat.ownerPeerId ?? '').trim().isEmpty &&
        knownOwnerPeerId.isNotEmpty) {
      chat.ownerPeerId = knownOwnerPeerId;
    }
    chats[groupId] = chat;
    await persistChatSummary(chat);

    if (action == 'add' &&
        senderIsAdmin &&
        chat.isOwner(localPeerId) &&
        direct) {
      for (final peer in resolvedPayload.changedPeerIds.toSet()) {
        if (peer != localPeerId &&
            peer != sourcePeerId &&
            members.contains(peer)) {
          await confirmInviter(chat, peer, sourcePeerId);
        }
      }
    }
    if (action == 'confirm_inviter' &&
        chat.memberPeerIds.contains(localPeerId) &&
        resolvedPayload.changedPeerIds.length == 1) {
      final inviter = resolvedPayload.changedPeerIds.single;
      if (inviter != localPeerId && chat.canManageParticipants(inviter)) {
        final codec = ChatOutboundCodec(localPeerIdProvider: () => localPeerId);
        await sendControlMessage(
          inviter,
          kind: 'groupKeyRequest',
          text: codec.encodeGroupKeyRequestPayload(
            groupId: groupId,
            ownerPeerId: ownerPeerId,
            failedMessageId: msg.id,
          ),
        );
      }
    }
    if (isMembershipMutation && !members.contains(localPeerId)) {
      AppFileLogger.context.event(
        DiagnosticEventCode.chatInboundAdmission,
        DiagnosticComponent.chat,
        DiagnosticStage.persist,
        DiagnosticResult.success,
        checkpoint: DiagnosticCheckpoint.chatControlGroupMembers,
        reason: DiagnosticReason.groupSenderNotMember,
      );
    }
    if (action == 'avatar') {
      final avatarBlobId = (resolvedPayload.avatarBlobId ?? '').trim();
      if (avatarBlobId.isNotEmpty) {
        final knownOwner = knownOwnerPeerId;
        if (knownOwner.isNotEmpty && sourcePeerId != knownOwner) {
          developer.log(
            'group avatar drop: sender is not owner group=$groupId sender=$sourcePeerId',
            name: 'chat',
          );
          notifyMessageUpdated(groupId);
          return;
        }
        final incomingRevision = resolvedPayload.avatarRevision ?? 0;
        final currentRevision = chat.avatarRevision > 0
            ? chat.avatarRevision
            : (chat.avatarPath?.trim().isNotEmpty == true ? 1 : 0);
        final updatedAtMs =
            resolvedPayload.avatarUpdatedAtMs ??
            DateTime.now().millisecondsSinceEpoch;
        if (incomingRevision > 0) {
          if (incomingRevision <= currentRevision) {
            notifyMessageUpdated(groupId);
            return;
          }
        } else if (updatedAtMs <= chat.avatarUpdatedAtMs) {
          // Legacy sender without monotonic avatar revision.
          notifyMessageUpdated(groupId);
          return;
        }
        final blob = await downloadBlob(avatarBlobId);
        if (blob.isNotFound) {
          throw StateError('Group avatar blob unavailable');
        }
        final decrypted = await decryptGroupBytes(
          groupId: groupId,
          encryptedBytes: blob.payload,
        );
        final avatarBytes = decrypted ?? blob.payload;
        final avatarMime = resolvedPayload.avatarMimeType?.trim();
        final previousRevision = chat.avatarRevision;
        chat.avatarRevision = incomingRevision > 0
            ? incomingRevision
            : (currentRevision == 0 ? 1 : currentRevision);
        try {
          await saveGroupAvatarBytes(
            groupChat: chat,
            bytes: avatarBytes,
            mimeType: avatarMime?.isNotEmpty == true
                ? avatarMime!
                : 'image/png',
            updatedAtMs: updatedAtMs,
          );
        } catch (_) {
          chat.avatarRevision = previousRevision;
          rethrow;
        }
      }
    }
    notifyMessageUpdated(groupId);
  }

  Future<bool> _isExpectedLocalAdminDelegation(
    Object? rawToken, {
    required String groupId,
    required String localPeerId,
    required int delegationVersion,
  }) {
    if (rawToken is! Map) return Future<bool>.value(false);
    final token = Map<String, dynamic>.from(rawToken);
    return GroupAdminDelegationValidator.isUsable(
      token,
      groupId: groupId,
      adminPeerId: localPeerId,
      delegationVersion: delegationVersion,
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
    final groupId = payload.groupId;
    final leavingPeerId = sourcePeerId(msg);
    if (groupId.isEmpty || leavingPeerId.isEmpty) {
      return;
    }
    final chat = chats[groupId];
    if (chat == null || !chat.isGroup) {
      developer.log(
        'group leave drop: unknown group=$groupId from=$leavingPeerId',
        name: 'chat',
      );
      return;
    }
    final ownerPeerId = (chat.ownerPeerId ?? payload.ownerPeerId).trim();
    if (ownerPeerId.isNotEmpty && leavingPeerId == ownerPeerId) {
      developer.log(
        'group leave drop: owner cannot leave via leave action group=$groupId',
        name: 'chat',
      );
      return;
    }
    if (!chat.memberPeerIds.contains(leavingPeerId)) {
      developer.log(
        'group leave drop: sender is not member group=$groupId from=$leavingPeerId',
        name: 'chat',
      );
      return;
    }

    final previousMembers = chat.memberPeerIds.toList(growable: false);
    chat.memberPeerIds = previousMembers
        .where((peerId) => peerId != leavingPeerId)
        .toSet()
        .toList(growable: false);
    if (payload.groupName.isNotEmpty) {
      chat.name = payload.groupName;
    }
    if (ownerPeerId.isNotEmpty) {
      chat.ownerPeerId = ownerPeerId;
    }
    await persistChatSummary(chat);

    if (ownerPeerId == localPeerId) {
      await syncGroupMembershipWithRelay(chat);
      await rotateGroupKey(chat, recipients: chat.memberPeerIds);
      await broadcastGroupMembersUpdate(
        groupChat: chat,
        recipients: <String>{...previousMembers}.toList(growable: false),
        action: 'group_remove_member',
        changedPeerIds: <String>[leavingPeerId],
      );
    }
    notifyMessageUpdated(groupId);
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
    if (blobRef.chatPeerId != groupId || blobRef.blobId.isEmpty) {
      logGroupFlow(
        'group blob-ref drop group=$groupId source=${sourcePeerId(msg)} '
        'chatPeerId=${blobRef.chatPeerId} blob=${blobRef.blobId}',
      );
      return;
    }
    if (existingGroupChat == null && blobRef.memberPeerIds.isNotEmpty) {
      final members = <String>{
        ...blobRef.memberPeerIds,
        sourcePeerId(msg),
        localPeerId,
      };
      groupChat.memberPeerIds = members.toList(growable: false);
    }
    final groupName = blobRef.groupName?.trim();
    if (groupName != null && groupName.isNotEmpty) {
      groupChat.name = groupName;
    }
    final ownerPeerId = blobRef.ownerPeerId;
    if (existingGroupChat == null &&
        ownerPeerId != null &&
        ownerPeerId.isNotEmpty) {
      groupChat.ownerPeerId = ownerPeerId;
    }
    groupChat.isGroup = true;
    await persistChatSummary(groupChat);

    if (blobRef.contentKind == 'text') {
      logGroupFlow(
        'group blob-ref text start group=$groupId source=${sourcePeerId(msg)} blob=${blobRef.blobId}',
      );
      final text = await restoreGroupBlobText(
        groupId: groupId,
        blobId: blobRef.blobId,
        relayServers: blobRef.blobRelayServers,
        fallback: blobRef.textPreview,
      );
      if (text == null || text.isEmpty) {
        logGroupFlow(
          'group blob-ref text drop group=$groupId source=${sourcePeerId(msg)} blob=${blobRef.blobId}',
        );
        throw GroupInboundDeferredException(
          'group blob text restore failed group=$groupId messageId=${blobRef.messageId} blob=${blobRef.blobId}',
          diagnosticReason: DiagnosticReason.mediaDeferred,
        );
      }
      final incoming = Message(
        id: blobRef.messageId,
        peerId: groupId,
        text: text,
        senderPeerId: sourcePeerId(msg),
        incoming: true,
        timestamp: msg.sentAt,
        replyToMessageId: msg.replyToMessageId,
        replyToSenderPeerId: msg.replyToSenderPeerId,
        replyToSenderLabel: msg.replyToSenderLabel,
        replyToTextPreview: msg.replyToTextPreview,
        replyToKind: msg.replyToKind,
        status: MessageStatus.sent,
        isRead: false,
      );
      await appendMessage(groupId, incoming);
      logGroupFlow(
        'group blob-ref text appended group=$groupId source=${sourcePeerId(msg)} messageId=${incoming.id}',
      );
      notifyMessageUpdated(groupId);
      notifyNewMessage(
        ChatMessage(id: blobRef.messageId, peerId: groupId, text: text),
      );
      await showMessageNotification(
        fromPeerId: notificationSenderLabel,
        message: text,
        chatId: groupId,
        messageId: blobRef.messageId,
        senderPeerId: sourcePeerId(msg),
        groupTitle: notificationSenderLabel,
        badgeCount: unreadMessagesCount(),
      ).catchError((error) {
        developer.log('notification error: $error', name: 'chat');
      });
      return;
    }

    if (blobRef.contentKind == 'avatar') {
      logGroupFlow(
        'group blob-ref avatar start group=$groupId source=${sourcePeerId(msg)} blob=${blobRef.blobId}',
      );
      final blob = await downloadBlob(blobRef.blobId);
      if (blob.isNotFound) {
        throw StateError('Group avatar blob unavailable');
      }
      final avatarBytes = await decodeGroupBlobBytes(
        groupId: groupId,
        encryptedBytes: blob.payload,
      );
      final avatarMime = blobRef.mimeType;
      final legacyUpdatedAtMs =
          int.tryParse(blobRef.messageId.replaceFirst('avatar:', '')) ??
          msg.sentAt.millisecondsSinceEpoch;
      if (legacyUpdatedAtMs <= groupChat.avatarUpdatedAtMs) {
        return;
      }
      await saveGroupAvatarBytes(
        groupChat: groupChat,
        bytes: avatarBytes,
        mimeType: avatarMime?.isNotEmpty == true ? avatarMime! : 'image/png',
        updatedAtMs: legacyUpdatedAtMs,
      );
      notifyMessageUpdated(groupId);
      return;
    }

    if (blobRef.contentKind != 'media') {
      logGroupFlow(
        'group blob-ref drop unsupported content group=$groupId content=${blobRef.contentKind}',
      );
      return;
    }
    final fileName = (blobRef.fileName ?? '').trim();
    if (fileName.isEmpty) {
      AppFileLogger.log(
        '[chat_media] inbound-group-failed peerId=$groupId groupId=$groupId '
        'messageId=${blobRef.messageId} blobId=${blobRef.blobId} '
        'fileName=- exception=empty-file-name',
      );
      return;
    }
    final incoming = Message(
      id: blobRef.messageId,
      peerId: groupId,
      text: fileName,
      senderPeerId: sourcePeerId(msg),
      incoming: true,
      timestamp: msg.sentAt,
      mediaReceivedAt: DateTime.now().toUtc(),
      kind: MessageKind.file,
      fileName: fileName,
      mimeType: blobRef.mimeType,
      transferId: groupBlobTransferId(
        groupId: groupId,
        messageId: blobRef.messageId,
        blobId: blobRef.blobId,
        blobRelayServers: blobRef.blobRelayServers,
      ),
      fileSizeBytes: blobRef.fileSizeBytes,
      replyToMessageId: msg.replyToMessageId,
      replyToSenderPeerId: msg.replyToSenderPeerId,
      replyToSenderLabel: msg.replyToSenderLabel,
      replyToTextPreview: msg.replyToTextPreview,
      replyToKind: msg.replyToKind,
      status: MessageStatus.sent,
      isRead: false,
    );
    await appendMessage(groupId, incoming);
    AppFileLogger.log(
      '[chat_media] inbound-group-appended peerId=$groupId groupId=$groupId '
      'messageId=${incoming.id} blobId=${blobRef.blobId} '
      'transferId=${incoming.transferId ?? '-'} metadata=redacted '
      'bytes=${blobRef.fileSizeBytes ?? 0} '
      'localFilePath=${incoming.localFilePath ?? '-'} '
      'transferStatus=${incoming.transferStatus ?? '-'}',
    );
    logGroupFlow(
      'group blob-ref media appended group=$groupId source=${sourcePeerId(msg)} messageId=${incoming.id}',
    );
    notifyMessageUpdated(groupId);
    restoreMediaInBackground(incoming, isGroup: true, force: false);
    notifyNewMessage(
      ChatMessage(
        id: blobRef.messageId,
        peerId: groupId,
        text: fileName,
        kind: 'file',
        fileName: fileName,
        mimeType: blobRef.mimeType,
      ),
    );
    await showMessageNotification(
      fromPeerId: notificationSenderLabel,
      message: fileName,
      chatId: groupId,
      messageId: blobRef.messageId,
      senderPeerId: sourcePeerId(msg),
      groupTitle: notificationSenderLabel,
      badgeCount: unreadMessagesCount(),
    ).catchError((error) {
      developer.log('notification error: $error', name: 'chat');
    });
  }
}

class GroupInboundDeferredException extends ReliableDeliveryDeferredException {
  const GroupInboundDeferredException(
    super.reason, {
    super.acknowledgeImmediately,
    super.diagnosticReason = DiagnosticReason.decryptDeferred,
  });

  @override
  String toString() => 'GroupInboundDeferredException($reason)';
}
