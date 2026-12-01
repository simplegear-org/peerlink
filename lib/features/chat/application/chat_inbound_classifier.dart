// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_key_version_hint.dart';
import 'chat_outbound_codec.dart';
import 'package:peerlink/core/runtime/account_membership_update_payload.dart';
import 'package:peerlink/core/runtime/account_pairing_payload.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';

typedef DecodePayload = Map<String, dynamic>? Function(String text);
typedef DecodeAccountPairRequest =
    AccountPairingRequestPayload? Function(ChatMessage msg);
typedef DecodeAccountPairApproval =
    AccountPairingApprovalPayload? Function(ChatMessage msg);
typedef DecodeAccountPairRejection =
    AccountPairingRejectedPayload? Function(ChatMessage msg);
typedef DecodeAccountMembershipUpdate =
    AccountMembershipUpdatePayload? Function(ChatMessage msg);

class ChatInboundClassifier {
  final DecodePayload decodeGroupInvitePayload;
  final DecodePayload decodeGroupKeyPayload;
  final DecodePayload decodeGroupDeletePayload;
  final DecodePayload decodeGroupChatDeletePayload;
  final DecodePayload decodeGroupMembersPayload;
  final DecodePayload decodeGroupMessagePayload;
  final DecodePayload decodeGroupSecurePayloadRaw;
  final DecodePayload decodeGroupKeyRequestPayload;
  final DecodePayload decodeDirectBlobRefPayload;
  final DecodePayload decodeGroupBlobRefPayload;
  final DecodePayload decodeMessageReceiptPayload;
  final DecodeAccountPairRequest decodeAccountPairRequestPayload;
  final DecodeAccountPairApproval decodeAccountPairApprovalPayload;
  final DecodeAccountPairRejection decodeAccountPairRejectionPayload;
  final DecodeAccountMembershipUpdate decodeAccountMembershipUpdatePayload;

  const ChatInboundClassifier({
    required this.decodeGroupInvitePayload,
    required this.decodeGroupKeyPayload,
    required this.decodeGroupDeletePayload,
    required this.decodeGroupChatDeletePayload,
    required this.decodeGroupMembersPayload,
    required this.decodeGroupMessagePayload,
    required this.decodeGroupSecurePayloadRaw,
    required this.decodeGroupKeyRequestPayload,
    required this.decodeDirectBlobRefPayload,
    required this.decodeGroupBlobRefPayload,
    required this.decodeMessageReceiptPayload,
    required this.decodeAccountPairRequestPayload,
    required this.decodeAccountPairApprovalPayload,
    required this.decodeAccountPairRejectionPayload,
    required this.decodeAccountMembershipUpdatePayload,
  });

  IncomingChatDispatch classifyIncomingMessage(ChatMessage msg) {
    if (msg.kind == 'groupKeyAck' ||
        msg.text.startsWith(ChatOutboundCodec.groupKeyAckPrefix)) {
      final raw = ChatOutboundCodec.decodeGroupKeyAck(msg.text);
      if (msg.kind != 'groupKeyAck' ||
          raw == null ||
          raw['type'] != 'group_key_ack' ||
          raw['v'] != 1) {
        return const IncomingIgnoredDispatch();
      }
      final id = raw['groupId'],
          sender = raw['senderPeerId'],
          fp = raw['keyFingerprint'],
          version = raw['keyVersion'];
      if (id is! String ||
          id.isEmpty ||
          sender is! String ||
          sender.isEmpty ||
          fp is! String ||
          fp.length != 64 ||
          !RegExp(r'^[a-f0-9]+$').hasMatch(fp) ||
          version is! int ||
          parseGroupKeyVersionHint(version) == null) {
        return const IncomingIgnoredDispatch();
      }
      return IncomingGroupKeyAckDispatch(id, version, fp, sender);
    }
    if (msg.kind == 'delete') {
      return const IncomingDeleteDispatch();
    }
    if (msg.kind == 'profileAvatar') {
      return const IncomingProfileAvatarDispatch();
    }
    if (msg.kind == 'profileAvatarRemove') {
      return const IncomingProfileAvatarRemoveDispatch();
    }
    if (msg.kind == 'profileAvatarQuery') {
      return const IncomingProfileAvatarQueryDispatch();
    }
    if (msg.kind == 'profileUsername') {
      return const IncomingProfileUsernameDispatch();
    }
    final groupInvite = normalizeGroupInvitePayload(msg.text);
    if (groupInvite != null) {
      return IncomingGroupInviteDispatch(groupInvite);
    }
    final groupKey = normalizeGroupKeyPayload(msg.text);
    if (groupKey != null) {
      return IncomingGroupKeyDispatch(groupKey);
    }
    final groupKeyRequest = normalizeGroupKeyRequestPayload(msg.text);
    if (groupKeyRequest != null) {
      return IncomingGroupKeyRequestDispatch(groupKeyRequest);
    }
    final groupDelete = normalizeGroupDeletePayload(msg.text);
    if (groupDelete != null) {
      return IncomingGroupDeleteDispatch(groupDelete);
    }
    final groupChatDelete = normalizeGroupChatDeletePayload(msg.text);
    if (groupChatDelete != null) {
      return IncomingGroupChatDeleteDispatch(groupChatDelete);
    }
    final groupMembers = normalizeGroupMembersPayload(msg.text);
    if (groupMembers != null) {
      return IncomingGroupMembersDispatch(groupMembers);
    }
    final groupMessage = normalizeGroupMessagePayload(msg.text);
    if (groupMessage != null) {
      return IncomingGroupMessageDispatch(groupMessage);
    }
    final groupSecure = normalizeGroupSecurePayload(msg.text);
    if (groupSecure != null) {
      return IncomingGroupSecureDispatch(groupSecure);
    }
    final blobRef = decodeIncomingBlobRefPayload(msg.text);
    if (blobRef != null && blobRef.isDirect) {
      return IncomingDirectBlobRefDispatch(blobRef);
    }
    final receipt = normalizeMessageReceiptPayload(msg.text);
    if (receipt != null) {
      return IncomingMessageReceiptDispatch(receipt);
    }
    final pairingRequest = decodeAccountPairRequestPayload(msg);
    if (pairingRequest != null) {
      return IncomingAccountPairRequestDispatch(pairingRequest);
    }
    final pairingApproval = decodeAccountPairApprovalPayload(msg);
    if (pairingApproval != null) {
      return IncomingAccountPairApprovalDispatch(pairingApproval);
    }
    final pairingRejection = decodeAccountPairRejectionPayload(msg);
    if (pairingRejection != null) {
      return IncomingAccountPairRejectionDispatch(pairingRejection);
    }
    final membershipUpdate = decodeAccountMembershipUpdatePayload(msg);
    if (membershipUpdate != null) {
      return IncomingAccountMembershipUpdateDispatch(membershipUpdate);
    }
    final isDisplayableKind = msg.kind == 'text' || msg.kind == 'file';
    if (isDisplayableKind) {
      return const IncomingDisplayableDispatch();
    }
    return const IncomingIgnoredDispatch();
  }

  IncomingBlobRefPayload? decodeIncomingBlobRefPayload(String text) {
    final direct = decodeDirectBlobRefPayload(text);
    if (direct != null) {
      return normalizeBlobRefPayload(
        direct,
        targetKind: 'direct',
        chatPeerId: (direct['peerId'] as String? ?? '').trim(),
        messageId: (direct['messageId'] as String? ?? '').trim(),
      );
    }

    final group = decodeGroupBlobRefPayload(text);
    if (group != null) {
      return normalizeBlobRefPayload(
        group,
        targetKind: 'group',
        chatPeerId: (group['groupId'] as String? ?? '').trim(),
        messageId: (group['groupMessageId'] as String? ?? '').trim(),
      );
    }
    return null;
  }

  IncomingMessageReceiptPayload? normalizeMessageReceiptPayload(String text) {
    final raw = decodeMessageReceiptPayload(text);
    if (raw == null) {
      return null;
    }
    final chatId = (raw['chatId'] as String? ?? '').trim();
    final status = (raw['status'] as String? ?? '').trim();
    final senderPeerId = (raw['senderPeerId'] as String? ?? '').trim();
    final atMsRaw = raw['atMs'];
    final atMs = atMsRaw is int ? atMsRaw : int.tryParse('${atMsRaw ?? ''}');
    final messageIds = _readStringList(raw['messageIds']);
    if (chatId.isEmpty ||
        senderPeerId.isEmpty ||
        messageIds.isEmpty ||
        atMs == null ||
        atMs <= 0 ||
        (status != 'delivered' && status != 'read')) {
      return null;
    }
    return IncomingMessageReceiptPayload(
      chatId: chatId,
      isGroup: raw['chatKind'] == 'group',
      messageIds: messageIds,
      status: status,
      senderPeerId: senderPeerId,
      atMs: atMs,
      raw: raw,
    );
  }

  IncomingGroupInvitePayload? normalizeGroupInvitePayload(String text) {
    final raw = decodeGroupInvitePayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    final groupName = (raw['groupName'] as String? ?? '').trim();
    if (groupId.isEmpty || groupName.isEmpty) {
      return null;
    }
    final memberPeerIds = _readStringList(raw['memberPeerIds']);
    return IncomingGroupInvitePayload(
      groupId: groupId,
      groupName: groupName,
      memberPeerIds: memberPeerIds,
      ownerPeerId: (raw['ownerPeerId'] as String?)?.trim(),
      raw: raw,
    );
  }

  IncomingGroupMessagePayload? normalizeGroupMessagePayload(String text) {
    final raw = decodeGroupMessagePayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    final groupMessageId = (raw['groupMessageId'] as String? ?? '').trim();
    final messageText = (raw['text'] as String? ?? '').trim();
    if (groupId.isEmpty || groupMessageId.isEmpty || messageText.isEmpty) {
      return null;
    }
    final memberPeerIds = _readStringList(raw['memberPeerIds']);
    return IncomingGroupMessagePayload(
      groupId: groupId,
      groupMessageId: groupMessageId,
      text: messageText,
      groupName: (raw['groupName'] as String? ?? '').trim(),
      memberPeerIds: memberPeerIds,
      ownerPeerId: (raw['ownerPeerId'] as String?)?.trim(),
      raw: raw,
    );
  }

  IncomingGroupDeletePayload? normalizeGroupDeletePayload(String text) {
    final raw = decodeGroupDeletePayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    final groupMessageId = (raw['groupMessageId'] as String? ?? '').trim();
    if (groupId.isEmpty || groupMessageId.isEmpty) {
      return null;
    }
    return IncomingGroupDeletePayload(
      groupId: groupId,
      groupMessageId: groupMessageId,
      raw: raw,
    );
  }

  IncomingGroupChatDeletePayload? normalizeGroupChatDeletePayload(String text) {
    final raw = decodeGroupChatDeletePayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    if (groupId.isEmpty) {
      return null;
    }
    return IncomingGroupChatDeletePayload(
      groupId: groupId,
      groupName: (raw['groupName'] as String? ?? '').trim(),
      memberPeerIds: _readStringList(raw['memberPeerIds']),
      ownerPeerId: (raw['ownerPeerId'] as String?)?.trim(),
      senderPeerId: (raw['senderPeerId'] as String?)?.trim(),
      raw: raw,
    );
  }

  IncomingGroupMembersPayload? normalizeGroupMembersPayload(String text) {
    final raw = decodeGroupMembersPayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    final rawMembers = raw['memberPeerIds'];
    if (groupId.isEmpty || rawMembers is! List) {
      return null;
    }
    final rawUpdatedAtMs = raw['avatarUpdatedAtMs'];
    final updatedAtMs = rawUpdatedAtMs is int
        ? rawUpdatedAtMs
        : int.tryParse('${rawUpdatedAtMs ?? ''}');
    final rawRevision = raw['avatarRevision'];
    final avatarRevision = rawRevision is int
        ? rawRevision
        : int.tryParse('${rawRevision ?? ''}');
    return IncomingGroupMembersPayload(
      groupId: groupId,
      groupName: (raw['groupName'] as String? ?? '').trim(),
      ownerPeerId: (raw['ownerPeerId'] as String? ?? '').trim(),
      action: (raw['action'] as String? ?? '').trim(),
      memberPeerIds: _readStringList(rawMembers),
      adminPeerIds: _readStringList(raw['adminPeerIds']),
      changedPeerIds: _readStringList(raw['changedPeerIds']),
      avatarBlobId: (raw['avatarBlobId'] as String?)?.trim(),
      avatarMimeType: (raw['avatarMimeType'] as String?)?.trim(),
      avatarUpdatedAtMs: updatedAtMs,
      avatarRevision: avatarRevision,
      raw: raw,
    );
  }

  IncomingGroupKeyPayload? normalizeGroupKeyPayload(String text) {
    final raw = decodeGroupKeyPayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    final groupKey = (raw['groupKey'] as String? ?? '').trim();
    if (groupId.isEmpty || groupKey.isEmpty) {
      return null;
    }
    final keyVersion = raw.containsKey('keyVersion')
        ? parseGroupKeyVersionHint(raw['keyVersion'])
        : 1;
    if (keyVersion == null) return null;
    return IncomingGroupKeyPayload(
      groupId: groupId,
      groupKey: groupKey,
      keyVersion: keyVersion,
      raw: raw,
    );
  }

  IncomingGroupKeyRequestPayload? normalizeGroupKeyRequestPayload(String text) {
    final raw = decodeGroupKeyRequestPayload(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    final ownerPeerId = (raw['ownerPeerId'] as String? ?? '').trim();
    final requesterPeerId = (raw['requesterPeerId'] as String? ?? '').trim();
    final failedMessageId = (raw['failedMessageId'] as String? ?? '').trim();
    final currentKeyVersion = raw['currentKeyVersion'];
    final requested = raw['requestedKeyVersion'];
    if (raw.containsKey('requestedKeyVersion') &&
        (requested is! int || parseGroupKeyVersionHint(requested) == null)) {
      return null;
    }
    final failedSender = raw['failedSenderPeerId'];
    final fingerprint = raw['currentKeyFingerprint'];
    if (currentKeyVersion != null &&
        (currentKeyVersion is! int ||
            currentKeyVersion < 0 ||
            currentKeyVersion >= GroupKeyService.maxSafeKeyVersion)) {
      return null;
    }
    if (fingerprint != null &&
        (fingerprint is! String ||
            fingerprint.length != 64 ||
            !RegExp(r'^[a-f0-9]+$').hasMatch(fingerprint) ||
            currentKeyVersion == null ||
            currentKeyVersion == 0)) {
      return null;
    }
    if (groupId.isEmpty || ownerPeerId.isEmpty || requesterPeerId.isEmpty) {
      return null;
    }
    return IncomingGroupKeyRequestPayload(
      groupId: groupId,
      ownerPeerId: ownerPeerId,
      requesterPeerId: requesterPeerId,
      failedMessageId: failedMessageId,
      currentKeyVersion: currentKeyVersion as int?,
      requestedKeyVersion: requested as int?,
      failedSenderPeerId: failedSender is String ? failedSender.trim() : null,
      currentKeyFingerprint: fingerprint as String?,
      raw: raw,
    );
  }

  IncomingGroupSecurePayload? normalizeGroupSecurePayload(String text) {
    final raw = decodeGroupSecurePayloadRaw(text);
    if (raw == null) {
      return null;
    }
    final groupId = (raw['groupId'] as String? ?? '').trim();
    if (groupId.isEmpty) {
      return null;
    }
    return IncomingGroupSecurePayload(groupId: groupId, raw: raw);
  }

  IncomingBlobRefPayload? normalizeBlobRefPayload(
    Map<String, dynamic> raw, {
    required String targetKind,
    required String chatPeerId,
    required String messageId,
  }) {
    final blobId = (raw['blobId'] as String? ?? '').trim();
    if (chatPeerId.isEmpty || messageId.isEmpty || blobId.isEmpty) {
      return null;
    }
    return IncomingBlobRefPayload(
      targetKind: targetKind,
      chatPeerId: chatPeerId,
      messageId: messageId,
      contentKind: (raw['contentKind'] as String? ?? '').trim(),
      blobId: blobId,
      fileName: (raw['fileName'] as String?)?.trim(),
      mimeType: (raw['mimeType'] as String?)?.trim(),
      fileSizeBytes: raw['fileSizeBytes'] as int?,
      textPreview: (raw['textPreview'] as String?)?.trim(),
      groupName: (raw['groupName'] as String?)?.trim(),
      memberPeerIds: _readStringList(raw['memberPeerIds']),
      ownerPeerId: (raw['ownerPeerId'] as String?)?.trim(),
      blobRelayServers: _readStringList(raw['blobRelayServers']),
      raw: raw,
    );
  }

  List<String> _readStringList(Object? raw) {
    if (raw is! List) {
      return <String>[];
    }
    final values = <String>[];
    for (final item in raw) {
      if (item is String && item.trim().isNotEmpty) {
        values.add(item.trim());
      }
    }
    return values;
  }
}
