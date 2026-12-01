// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/messaging/reliable_operation_id.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/security/account_identity.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/profile/application/profile_transport.dart';
import 'dart:typed_data';
import 'package:peerlink/core/push/push_event_service.dart';
import 'package:peerlink/core/push/push_event_factory.dart';

/// Minimal inbound capabilities backed by identity and reliable relay services.
/// It intentionally does not expose a node, calls or any UI state.
class HeadlessInboundRuntimeAdapter
    implements InboundAccountPort, GroupFlowRuntimePort, ProfileTransport {
  const HeadlessInboundRuntimeAdapter({
    required IdentityService identity,
    required ReliableMessagingService messaging,
    required PushEventService pushEvents,
  }) : _identity = identity,
       _messaging = messaging,
       _pushEvents = pushEvents;
  final PushEventService _pushEvents;

  final IdentityService _identity;
  final ReliableMessagingService _messaging;

  @override
  Future<String> uploadBlob({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
  }) => _messaging.storeBlob(
    scopeKind: scopeKind,
    targetId: targetId,
    fileName: fileName,
    mimeType: mimeType,
    bytes: bytes,
    blobId: blobId,
  );

  @override
  String get peerId => _identity.nodeId;

  @override
  Future<int> pollRelay({List<String>? relayServers}) =>
      _messaging.pollRelay(relayServers: relayServers);

  @override
  Future<void> updateRelayGroupMembers({
    required String groupId,
    required String ownerPeerId,
    required List<String> memberPeerIds,
    int? delegationVersion,
    List<String> adminPeerIds = const <String>[],
    String? memberAction,
    List<String> changedPeerIds = const <String>[],
    Map<String, dynamic>? adminDelegation,
    bool requireConfirmation = false,
  }) => _messaging.updateGroupMembers(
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

  Future<void> sendAcceptedGroupKeyControlWake(AcceptedGroupKeyControl event) =>
      _pushEvents.sendGroupKeyControlWake(
        recipient: event.recipient,
        groupId: event.groupId,
        version: event.version,
        relayHint: PushRelayHint(
          servers: event.relayServers,
          scopeKind: 'direct',
        ),
      );

  @override
  Future<void> sendDirectPushEvent({
    required String directPeerId,
    required String messageId,
    List<String>? relayServers,
    String? notificationType,
    String? relayServerId,
    String? relayScopeKind,
    String? relayBlobId,
    String? relayMessageId,
    Map<String, dynamic>? data,
  }) => _pushEvents.send(
    const PushEventFactory().buildDirectMessage(
      senderUserId: peerId,
      directPeerId: directPeerId,
      messageId: messageId,
      relayHint: PushRelayHint(
        serverId: relayServerId,
        servers: relayServers ?? const [],
        scopeKind: relayScopeKind ?? 'direct',
        blobId: relayBlobId,
        relayMessageId: relayMessageId,
      ),
      data: <String, dynamic>{
        ...?data,
        'wakeUpOnly': true,
        'purpose': 'control_wakeup',
      },
    ),
    logLabel: 'headless-control',
  );

  @override
  Future<AccountIdentity> applyAccountMembershipUpdate({
    required AccountIdentity incoming,
    required String actorDeviceId,
    required String action,
    required Iterable<String> affectedDeviceIds,
    required int updatedAtMs,
    required String signature,
  }) => _identity.applyAccountMembershipUpdate(
    incoming: incoming,
    actorDeviceId: actorDeviceId,
    action: action,
    affectedDeviceIds: affectedDeviceIds,
    updatedAtMs: updatedAtMs,
    signature: signature,
  );

  @override
  Future<List<Map<String, dynamic>>> issueRelayGroupAdminDelegations({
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

  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) {
    final id = ReliableOperationId.keyControlMessage(kind: kind, text: text);
    return _messaging
        .sendPayload(peerId, <String, dynamic>{
          'id': id ?? DateTime.now().microsecondsSinceEpoch.toString(),
          'text': text,
          'kind': kind,
        }, messageId: id)
        .then<void>((_) {});
  }

  @override
  Future<RelayBlobDownload> downloadBlob(
    String blobId, {
    List<String>? relayServers,
  }) => _messaging.fetchBlob(blobId, relayServers: relayServers);

  static ChatMessage toChatMessage(ReliableMessageEnvelope envelope) =>
      ChatMessage.fromReliableEnvelope(envelope);
}
