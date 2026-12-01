// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/security/account_identity.dart';
import 'package:peerlink/core/relay/relay_models.dart';

/// Narrow account-membership capability required by inbound control messages.
abstract interface class InboundAccountPort {
  Future<AccountIdentity> applyAccountMembershipUpdate({
    required AccountIdentity incoming,
    required String actorDeviceId,
    required String action,
    required Iterable<String> affectedDeviceIds,
    required int updatedAtMs,
    required String signature,
  });
}

/// Narrow relay capability used by group inbound control/content handlers.
abstract interface class InboundGroupRuntimePort {
  String get peerId;

  Future<List<Map<String, dynamic>>> issueRelayGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  });

  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  });

  Future<RelayBlobDownload> downloadBlob(
    String blobId, {
    List<String>? relayServers,
  });
}

/// Relay/control capabilities needed by reusable group workflows.
abstract interface class GroupFlowRuntimePort
    implements InboundGroupRuntimePort {
  Future<int> pollRelay({List<String>? relayServers});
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
  });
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
  });
}
