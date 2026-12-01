// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'chat_inbound_ports.dart';

/// Scoped capability view; never creates a runtime or a second protocol owner.
/// Blob-dependent text/avatar work stays at Relay until a bounded streaming
/// blob capability exists. Attachments themselves persist as deferred refs.
class BoundedGroupRuntimeAdapter implements GroupFlowRuntimePort {
  const BoundedGroupRuntimeAdapter(this.owner, this.execution);
  final GroupFlowRuntimePort owner;
  final InboundExecution execution;
  @override
  String get peerId => owner.peerId;
  @override
  Future<RelayBlobDownload> downloadBlob(
    String blobId, {
    List<String>? relayServers,
  }) async {
    execution.check(network: true);
    execution.diagnose(InboundDiagnostic.mediaDeferred);
    throw const InboundStopped(
      InboundRunStatus.retryRequired,
      reason: DiagnosticReason.mediaDeferred,
    );
  }

  @override
  Future<int> pollRelay({List<String>? relayServers}) async =>
      throw const InboundStopped(InboundRunStatus.retryRequired);
  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    execution.check();
    // Recovery/outgoing control belongs to the foreground durable owner. A
    // bounded request must not admit detached retries or prekey publication.
    throw const InboundStopped(InboundRunStatus.retryRequired);
  }

  @override
  Future<List<Map<String, dynamic>>> issueRelayGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  }) => execution.wait(
    () => owner.issueRelayGroupAdminDelegations(
      groupId: groupId,
      ownerPeerId: ownerPeerId,
      adminPeerIds: adminPeerIds,
      delegationVersion: delegationVersion,
    ),
  );
  @override
  Future<void> updateRelayGroupMembers({
    required String groupId,
    required String ownerPeerId,
    required List<String> memberPeerIds,
    int? delegationVersion,
    List<String> adminPeerIds = const [],
    String? memberAction,
    List<String> changedPeerIds = const [],
    Map<String, dynamic>? adminDelegation,
    bool requireConfirmation = false,
  }) => execution.wait(
    () => owner.updateRelayGroupMembers(
      groupId: groupId,
      ownerPeerId: ownerPeerId,
      memberPeerIds: memberPeerIds,
      delegationVersion: delegationVersion,
      adminPeerIds: adminPeerIds,
      memberAction: memberAction,
      changedPeerIds: changedPeerIds,
      adminDelegation: adminDelegation,
      requireConfirmation: requireConfirmation,
    ),
    network: true,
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
  }) => execution.wait(
    () => owner.sendDirectPushEvent(
      directPeerId: directPeerId,
      messageId: messageId,
      relayServers: relayServers,
      notificationType: notificationType,
      relayServerId: relayServerId,
      relayScopeKind: relayScopeKind,
      relayBlobId: relayBlobId,
      relayMessageId: relayMessageId,
      data: data,
    ),
    network: true,
  );
}
