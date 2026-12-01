// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/features/chat/application/group_admin_delegation_validator.dart';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';

class ChatGroupControlInboundHandler {
  const ChatGroupControlInboundHandler();

  String sourcePeerId(ChatMessage msg) {
    final senderPeerId = msg.senderPeerId?.trim();
    if (senderPeerId != null && senderPeerId.isNotEmpty) {
      return senderPeerId;
    }
    return msg.peerId.trim();
  }

  void logGroupFlow(String message) {
    developer.log(message, name: 'chat');
    AppFileLogger.log('[chat_group] $message');
  }

  Future<void> handleInvite(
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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    final sourcePeer = sourcePeerId(msg);
    logGroupFlow(
      'invite start source=$sourcePeer target=${msg.peerId} id=${msg.id}',
    );
    if (resolvedPayload == null) {
      logGroupFlow(
        'group invite drop: invalid payload from=$sourcePeer id=${msg.id}',
      );
      return;
    }
    final groupId = resolvedPayload.groupId;
    final groupName = resolvedPayload.groupName;
    if (groupId.isEmpty || groupName.isEmpty) {
      logGroupFlow(
        'group invite drop: missing group fields from=$sourcePeer id=${msg.id}',
      );
      return;
    }
    final memberPeerIds = <String>{...resolvedPayload.memberPeerIds};
    memberPeerIds.add(sourcePeer);
    memberPeerIds.add(localPeerId);
    final ownerPeerId = resolvedPayload.ownerPeerId;
    final resolvedOwner = (ownerPeerId != null && ownerPeerId.isNotEmpty)
        ? ownerPeerId
        : sourcePeer;
    final existing = chats[groupId];
    final rejoining =
        existing != null && !existing.memberPeerIds.contains(localPeerId);
    final existingOwner = existing?.ownerPeerId;
    if (existingOwner != null && existingOwner != resolvedOwner) return;
    if (!await _isTrustedInviteAuthority(
      sourcePeerId: sourcePeer,
      groupId: groupId,
      ownerPeerId: resolvedOwner,
      raw: resolvedPayload.raw,
      existing: existing,
    )) {
      logGroupFlow(
        'group invite drop: untrusted authority group=$groupId from=$sourcePeer',
      );
      return;
    }
    if (isGroupDeleted(groupId)) {
      if (resolvedOwner != localPeerId) {
        logGroupFlow(
          'group invite drop: group is deleted group=$groupId from=$sourcePeer',
        );
        return;
      }
      await restoreDeletedGroup(groupId);
    }

    final chat =
        chats[groupId] ??
        Chat(
          peerId: groupId,
          name: groupName,
          isGroup: true,
          memberPeerIds: memberPeerIds.toList(growable: false),
          ownerPeerId: resolvedOwner,
          messagesLoaded: true,
          hasMoreMessages: false,
        );

    chat.name = groupName;
    chat.isGroup = true;
    chat.memberPeerIds = memberPeerIds.toList(growable: false);
    chat.ownerPeerId = resolvedOwner;
    final admins = resolvedPayload.raw['adminPeerIds'];
    final version = resolvedPayload.raw['delegationVersion'];
    if (sourcePeer == resolvedOwner &&
        admins is List &&
        version is int &&
        version >= chat.delegationVersion) {
      if (version > chat.delegationVersion) chat.adminDelegations = {};
      chat.delegationVersion = version;
      chat.adminPeerIds = admins
          .whereType<String>()
          .where((id) => id != resolvedOwner && memberPeerIds.contains(id))
          .toSet()
          .toList();
    }
    chats[groupId] = chat;
    logGroupFlow(
      'group invite applied group=$groupId from=$sourcePeer members=${chat.memberPeerIds.length}',
    );

    final invitationMessage = Message(
      id: msg.id,
      peerId: groupId,
      text: 'Вас пригласили в чат "$groupName"',
      senderPeerId: sourcePeer,
      incoming: true,
      timestamp: msg.sentAt,
      status: MessageStatus.sent,
      isRead: false,
    );
    await appendMessage(groupId, invitationMessage);
    notifyMessageUpdated(groupId);
    if (sourcePeer != resolvedOwner &&
        (!chat.isAdmin(sourcePeer) || rejoining)) {
      await requestInviter(chat, sourcePeer);
    }
  }

  Future<bool> _isTrustedInviteAuthority({
    required String sourcePeerId,
    required String groupId,
    required String ownerPeerId,
    required Map<String, dynamic> raw,
    required Chat? existing,
  }) async {
    if (sourcePeerId == ownerPeerId) return true;
    final token = raw['adminDelegation'];
    if (token is! Map<String, dynamic>) return false;
    final version = token['delegationVersion'];
    if (version is! int ||
        (existing != null &&
            (version < existing.delegationVersion ||
                (version == existing.delegationVersion &&
                    version > 0 &&
                    !existing.isAdmin(sourcePeerId))))) {
      return false;
    }
    return GroupAdminDelegationValidator.isUsable(
      token,
      groupId: groupId,
      adminPeerId: sourcePeerId,
      delegationVersion: version,
      requiredPermissions: const {'members:add'},
    );
  }

  Future<void> handleKey(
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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    if (resolvedPayload == null) {
      return;
    }
    final groupId = resolvedPayload.groupId;
    final groupKey = resolvedPayload.groupKey;
    if (groupId.isEmpty || groupKey.isEmpty || isGroupDeleted(groupId)) {
      return;
    }
    await applyIncomingGroupKey(
      groupId: groupId,
      groupKeyBase64: groupKey,
      keyVersion: resolvedPayload.keyVersion,
    );
  }

  Future<void> handleDelete(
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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    if (resolvedPayload == null) {
      developer.log(
        'group delete drop: invalid payload from=${msg.peerId} id=${msg.id}',
        name: 'chat',
      );
      return;
    }
    final groupId = resolvedPayload.groupId;
    final groupMessageId = resolvedPayload.groupMessageId;
    if (groupId.isEmpty || groupMessageId.isEmpty) {
      developer.log(
        'group delete drop: missing fields from=${msg.peerId} id=${msg.id}',
        name: 'chat',
      );
      return;
    }
    final removed = await removeMessageByAuthorWithMediaCleanup(
      groupId,
      groupMessageId,
      sourcePeerId(msg),
    );
    if (!removed) {
      developer.log(
        '[chat] group delete out-of-sync group=$groupId messageId=$groupMessageId',
        name: 'chat',
      );
    }
    notifyMessageUpdated(groupId);
  }

  Future<void> handleChatDelete(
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
    final resolvedPayload = payload ?? normalizePayload(msg.text);
    final sourcePeer = sourcePeerId(msg);
    if (resolvedPayload == null) {
      developer.log(
        'group chat delete drop: invalid payload from=$sourcePeer id=${msg.id}',
        name: 'chat',
      );
      return;
    }
    final groupId = resolvedPayload.groupId;
    if (groupId.isEmpty) {
      developer.log(
        'group chat delete drop: missing groupId from=$sourcePeer id=${msg.id}',
        name: 'chat',
      );
      return;
    }
    if (!_isTrustedGroupChatDeleteOwner(
      sourcePeer,
      resolvedPayload,
      knownGroupOwnerPeerId: knownGroupOwnerPeerId,
    )) {
      developer.log(
        'group chat delete drop: sender is not owner group=$groupId sender=$sourcePeer',
        name: 'chat',
      );
      return;
    }
    await deleteChatLocal(
      groupId,
      rememberDeletedGroup: true,
      deletedByPeerId: sourcePeer,
    );
    developer.log(
      'group chat delete applied group=$groupId from=$sourcePeer',
      name: 'chat',
    );
  }

  bool _isTrustedGroupChatDeleteOwner(
    String senderPeerId,
    IncomingGroupChatDeletePayload payload, {
    required String? Function(String groupId) knownGroupOwnerPeerId,
  }) {
    final sender = senderPeerId.trim();
    if (sender.isEmpty) {
      return false;
    }
    final declaredSender = payload.senderPeerId?.trim();
    if (declaredSender != null &&
        declaredSender.isNotEmpty &&
        declaredSender != sender) {
      return false;
    }
    final knownOwner = knownGroupOwnerPeerId(payload.groupId);
    if (knownOwner == null || knownOwner != sender) {
      return false;
    }
    final payloadOwner = payload.ownerPeerId?.trim();
    if (payloadOwner != null &&
        payloadOwner.isNotEmpty &&
        payloadOwner != knownOwner) {
      return false;
    }
    return true;
  }
}
