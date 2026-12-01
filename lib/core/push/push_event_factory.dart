// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../calls/call_models.dart';
import '../security/group_key_version_hint.dart';
import '../runtime/account_membership_update_payload.dart';
import 'push_api_client.dart';

class PushRelayHint {
  final String? serverId;
  final List<String> servers;
  final String scopeKind;
  final String? blobId;
  final String? relayMessageId;

  const PushRelayHint({
    this.serverId,
    this.servers = const <String>[],
    required this.scopeKind,
    this.blobId,
    this.relayMessageId,
  });

  bool get isEmpty =>
      (serverId == null || serverId!.trim().isEmpty) &&
      servers.isEmpty &&
      (blobId == null || blobId!.trim().isEmpty) &&
      (relayMessageId == null || relayMessageId!.trim().isEmpty);
}

class PushEventDraft {
  final List<String> recipientUserIds;
  final Map<String, dynamic> payload;
  final Map<String, dynamic>? notification;
  final PushDeliveryOptions delivery;

  const PushEventDraft({
    required this.recipientUserIds,
    required this.payload,
    this.notification,
    this.delivery = const PushDeliveryOptions(),
  });
}

class PushEventFactory {
  const PushEventFactory();

  static const Set<String> _visibleChatNotificationTypes = <String>{
    'text',
    'photo',
    'video',
    'voice',
    'geo',
    'file',
  };

  PushEventDraft buildDirectMessage({
    required String senderUserId,
    required String directPeerId,
    required String messageId,
    PushServersMetadata? servers,
    PushRelayHint? relayHint,
    String? notificationType,
    Map<String, dynamic>? data,
  }) {
    final relayPayload = _buildRelayPayload(relayHint);
    final serversPayload = _buildServersPayload(servers);
    final payload = <String, dynamic>{
      'type': 'direct_update',
      'directPeerId': directPeerId,
      'lastSeq': messageId,
      'senderUserId': senderUserId,
      'purpose': 'message_wakeup',
      'schemaVersion': 'push-v1.1',
    };
    if (relayPayload != null) {
      payload['relay'] = relayPayload;
    }
    if (serversPayload != null) {
      payload['servers'] = serversPayload;
    }
    if (data != null && data.isNotEmpty) {
      payload.addAll(data);
    }
    return PushEventDraft(
      recipientUserIds: <String>[directPeerId],
      payload: payload,
      notification: _buildMessageNotification(notificationType),
    );
  }

  PushEventDraft buildGroupMessage({
    required String senderUserId,
    required String groupId,
    required String messageId,
    required List<String> recipientUserIds,
    PushServersMetadata? servers,
    PushRelayHint? relayHint,
    String? notificationType,
    int? keyVersion,
  }) {
    final relayPayload = _buildRelayPayload(relayHint);
    final serversPayload = _buildServersPayload(servers);
    final payload = <String, dynamic>{
      'type': 'group_update',
      'groupId': groupId,
      'lastSeq': messageId,
      'senderUserId': senderUserId,
      'purpose': 'message_wakeup',
      'schemaVersion': 'push-v1.1',
      if (parseGroupKeyVersionHint(keyVersion) != null)
        'keyVersion': keyVersion,
    };
    if (relayPayload != null) {
      payload['relay'] = relayPayload;
    }
    if (serversPayload != null) {
      payload['servers'] = serversPayload;
    }
    return PushEventDraft(
      recipientUserIds: recipientUserIds,
      payload: payload,
      notification: _buildMessageNotification(notificationType),
    );
  }

  PushEventDraft buildGroupKeyControlWake({
    required String senderUserId,
    required String recipient,
    required String messageId,
    required String groupId,
    required int version,
    PushServersMetadata? servers,
    PushRelayHint? relayHint,
  }) => buildDirectMessage(
    senderUserId: senderUserId,
    directPeerId: recipient,
    messageId: messageId,
    servers: servers,
    relayHint: relayHint,
    data: {
      'purpose': 'control_wakeup',
      'wakeUpOnly': true,
      'groupId': groupId,
      'keyVersion': version,
    },
  );

  PushEventDraft buildAccountMembershipUpdate({
    required String senderUserId,
    required String directPeerId,
    required AccountMembershipUpdatePayload update,
    PushServersMetadata? servers,
  }) {
    final serversPayload = _buildServersPayload(servers);
    final payload = <String, dynamic>{
      'type': 'account_membership_update',
      'purpose': 'control_wakeup',
      'accountMembershipUpdate': update.toJson(),
    };
    if (serversPayload != null) {
      payload['servers'] = serversPayload;
    }
    return PushEventDraft(
      recipientUserIds: <String>[directPeerId],
      payload: payload,
    );
  }

  PushEventDraft buildCallInvite({
    required String callerUserId,
    required String calleeUserId,
    required String callId,
    required CallMediaType mediaType,
    String? callerDisplayName,
    String? groupId,
    PushServersMetadata? servers,
    PushServersMetadata? priorityServers,
    bool standard = true,
    bool voip = true,
  }) {
    final serversPayload = _buildServersPayload(servers);
    final priorityServersPayload = _buildServersPayload(priorityServers);
    final payload = <String, dynamic>{
      'type': 'call_invite',
      'purpose': 'call',
      'callerUserId': callerUserId,
      'calleeUserId': calleeUserId,
      'callId': callId,
      'mediaType': mediaType.name,
      if (callerDisplayName?.trim().isNotEmpty ?? false)
        'callerDisplayName': callerDisplayName!.trim(),
    };
    final normalizedGroupId = groupId?.trim() ?? '';
    if (normalizedGroupId.isNotEmpty) {
      payload['groupId'] = normalizedGroupId;
    }
    if (serversPayload != null) {
      payload['servers'] = serversPayload;
    }
    if (priorityServersPayload != null) {
      payload['priority_servers'] = priorityServersPayload;
    }
    return PushEventDraft(
      recipientUserIds: <String>[calleeUserId],
      payload: payload,
      delivery: PushDeliveryOptions(standard: standard, voip: voip),
    );
  }

  PushEventDraft buildCallEnd({
    required String callerUserId,
    required String calleeUserId,
    required String callId,
    String? groupId,
    bool standard = true,
  }) {
    return PushEventDraft(
      recipientUserIds: <String>[calleeUserId],
      payload: <String, dynamic>{
        'type': 'call_end',
        'purpose': 'call',
        'callerUserId': callerUserId,
        'calleeUserId': calleeUserId,
        'callId': callId,
        'mediaType': 'end',
        'callAction': 'end',
        if (groupId?.trim().isNotEmpty ?? false) 'groupId': groupId!.trim(),
      },
      delivery: PushDeliveryOptions(standard: standard),
    );
  }

  Map<String, dynamic>? _buildMessageNotification(String? type) {
    final normalized = (type ?? '').trim().toLowerCase();
    if (!_visibleChatNotificationTypes.contains(normalized)) {
      return null;
    }
    return <String, dynamic>{
      'title': 'PeerLink X',
      'body': _displayNotificationType(normalized),
    };
  }

  String _displayNotificationType(String normalized) {
    switch (normalized) {
      case 'text':
        return 'Text';
      case 'photo':
        return 'Photo';
      case 'video':
        return 'Video';
      case 'voice':
        return 'Voice';
      case 'geo':
        return 'Location';
      case 'file':
        return 'File';
      default:
        return normalized[0].toUpperCase() +
            (normalized.length > 1 ? normalized.substring(1) : '');
    }
  }

  Map<String, dynamic>? _buildRelayPayload(PushRelayHint? relayHint) {
    if (relayHint == null || relayHint.isEmpty) {
      return null;
    }
    final serverId = relayHint.serverId?.trim();
    final servers =
        relayHint.servers
            .map((item) => item.trim())
            .where((item) => item.isNotEmpty)
            .toSet()
            .toList(growable: false)
          ..sort();
    final blobId = relayHint.blobId?.trim();
    final relayMessageId = relayHint.relayMessageId?.trim();
    return <String, dynamic>{
      if (serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      if (servers.isNotEmpty) 'servers': servers,
      'scopeKind': relayHint.scopeKind.trim(),
      if (blobId != null && blobId.isNotEmpty) 'blobId': blobId,
      if (relayMessageId != null && relayMessageId.isNotEmpty)
        'relayMessageId': relayMessageId,
    };
  }

  Map<String, dynamic>? _buildServersPayload(PushServersMetadata? servers) {
    if (servers == null) {
      return null;
    }
    return servers.toJson();
  }
}
