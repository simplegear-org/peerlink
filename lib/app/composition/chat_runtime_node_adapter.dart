// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';

import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/node/node_facade.dart';
import 'package:peerlink/core/node/peer_presence.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/relay/relay_server_status.dart';
import 'package:peerlink/core/runtime/account_membership_update_payload.dart';
import 'package:peerlink/core/runtime/network_event.dart';
import 'package:peerlink/core/runtime/network_event_bus.dart';
import 'package:peerlink/core/security/account_identity.dart';
import 'package:peerlink/core/signaling/signaling_service.dart';
import 'package:peerlink/core/turn/turn_allocator.dart';
import 'package:peerlink/core/turn/turn_server_config.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';

import 'package:peerlink/core/node/node_capability_apis.dart';

class ChatRuntimeNodeAdapter implements ChatRuntimeApi {
  const ChatRuntimeNodeAdapter(NodeFacade facade)
    : identity = facade,
      messaging = facade,
      network = facade,
      calls = facade,
      moderation = facade,
      events = facade;

  const ChatRuntimeNodeAdapter.ports({
    required this.identity,
    required this.messaging,
    required this.network,
    required this.calls,
    required this.moderation,
    required this.events,
  });
  final IdentityApi identity;
  final MessagingApi messaging;
  final NetworkApi network;
  final CallsApi calls;
  final ModerationApi moderation;
  final RuntimeEventsApi events;
  @override
  String get peerId => identity.peerId;
  @override
  String get accountId => identity.accountId;
  @override
  String get activeAccountId => identity.activeAccountId;
  @override
  String get homeAccountId => identity.homeAccountId;
  @override
  String get deviceId => identity.deviceId;
  @override
  AccountIdentity get accountIdentity => identity.accountIdentity;
  @override
  String? get endpointId => identity.endpointId;
  @override
  String? get fcmTokenHash => identity.fcmTokenHash;
  @override
  Map<String, dynamic> get identityBundleV3Json =>
      identity.identityBundleV3Json;

  @override
  Future<String> signInviteManifest(Map<String, dynamic> manifest) =>
      identity.signInviteManifest(manifest);

  @override
  Future<bool> trustPeerIdentityBundleV3(
    Map<String, dynamic> bundle, {
    String? expectedPeerId,
  }) {
    return identity.trustPeerIdentityBundleV3(
      bundle,
      expectedPeerId: expectedPeerId,
    );
  }

  @override
  Future<AccountIdentity> mergeAccountIdentity(AccountIdentity incoming) =>
      identity.mergeAccountIdentity(incoming);

  @override
  Future<AccountIdentity> resetToNewLocalAccount() =>
      identity.resetToNewLocalAccount();

  @override
  Future<void> clearPersistedIdentity({required bool preserveDeviceKeys}) =>
      identity.clearPersistedIdentity(preserveDeviceKeys: preserveDeviceKeys);

  @override
  Future<AccountIdentity> issueApprovedPairingAccountIdentity({
    required AccountDeviceIdentity requestedDevice,
    required String sessionId,
  }) {
    return identity.issueApprovedPairingAccountIdentity(
      requestedDevice: requestedDevice,
      sessionId: sessionId,
    );
  }

  @override
  Future<AccountIdentity> applyApprovedPairingAccountIdentity({
    required AccountIdentity incoming,
    required String expectedSessionId,
    required String expectedAccountId,
  }) {
    return identity.applyApprovedPairingAccountIdentity(
      incoming: incoming,
      expectedSessionId: expectedSessionId,
      expectedAccountId: expectedAccountId,
    );
  }

  @override
  Future<AccountIdentity> issueRevokedAccountIdentity({
    required Iterable<String> revokedDeviceIds,
  }) {
    return identity.issueRevokedAccountIdentity(
      revokedDeviceIds: revokedDeviceIds,
    );
  }

  @override
  Future<String> signAccountMembershipUpdate({
    required AccountIdentity identity,
    required String action,
    required Iterable<String> affectedDeviceIds,
    required int updatedAtMs,
  }) {
    return this.identity.signAccountMembershipUpdate(
      identity: identity,
      action: action,
      affectedDeviceIds: affectedDeviceIds,
      updatedAtMs: updatedAtMs,
    );
  }

  @override
  Future<AccountIdentity> applyAccountMembershipUpdate({
    required AccountIdentity incoming,
    required String actorDeviceId,
    required String action,
    required Iterable<String> affectedDeviceIds,
    required int updatedAtMs,
    required String signature,
  }) {
    return identity.applyAccountMembershipUpdate(
      incoming: incoming,
      actorDeviceId: actorDeviceId,
      action: action,
      affectedDeviceIds: affectedDeviceIds,
      updatedAtMs: updatedAtMs,
      signature: signature,
    );
  }

  @override
  Future<void> submitModerationReport(Map<String, dynamic> report) =>
      moderation.submitModerationReport(report);

  @override
  Future<void> submitModerationAppeal(String text) =>
      moderation.submitModerationAppeal(text);

  @override
  Future<Map<String, dynamic>?> fetchModerationStatus() =>
      moderation.fetchModerationStatus();

  @override
  Future<List<Map<String, dynamic>>> issueRelayGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  }) => messaging.issueRelayGroupAdminDelegations(
    groupId: groupId,
    ownerPeerId: ownerPeerId,
    adminPeerIds: adminPeerIds,
    delegationVersion: delegationVersion,
  );
  @override
  Future<ChatSendReceipt> sendPayload(
    String targetId, {
    ChatPayloadTargetKind targetKind = ChatPayloadTargetKind.direct,
    List<String>? recipients,
    required String text,
    String kind = 'text',
    String? messageId,
    String? fileName,
    String? mimeType,
    String? transferId,
    int? totalBytes,
    String? replyToMessageId,
    String? replyToSenderPeerId,
    String? replyToSenderLabel,
    String? replyToTextPreview,
    String? replyToKind,
  }) {
    return messaging.sendPayload(
      targetId,
      targetKind: targetKind,
      recipients: recipients,
      text: text,
      kind: kind,
      messageId: messageId,
      fileName: fileName,
      mimeType: mimeType,
      transferId: transferId,
      totalBytes: totalBytes,
      replyToMessageId: replyToMessageId,
      replyToSenderPeerId: replyToSenderPeerId,
      replyToSenderLabel: replyToSenderLabel,
      replyToTextPreview: replyToTextPreview,
      replyToKind: replyToKind,
    );
  }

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
  }) {
    return messaging.updateRelayGroupMembers(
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
  }

  @override
  Future<String> uploadBlob({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) {
    return messaging.uploadBlob(
      scopeKind: scopeKind,
      targetId: targetId,
      fileName: fileName,
      mimeType: mimeType,
      bytes: bytes,
      blobId: blobId,
      onProgress: onProgress,
    );
  }

  @override
  Future<RelayBlobStoreReceipt> uploadBlobWithReceipt({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) => messaging.uploadBlobWithReceipt(
    scopeKind: scopeKind,
    targetId: targetId,
    fileName: fileName,
    mimeType: mimeType,
    bytes: bytes,
    blobId: blobId,
    onProgress: onProgress,
  );

  @override
  Future<RelayBlobDownload> downloadBlob(
    String blobId, {
    List<String>? relayServers,
    void Function({
      required int receivedBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) {
    return messaging.downloadBlob(
      blobId,
      relayServers: relayServers,
      onProgress: onProgress,
    );
  }

  @override
  Future<Uint8List> encryptDirectBytes(String peerId, Uint8List plainBytes) =>
      messaging.encryptDirectBytes(peerId, plainBytes);

  @override
  Future<Uint8List> decryptDirectBytes(
    String peerId,
    Uint8List encryptedBytes,
  ) {
    return messaging.decryptDirectBytes(peerId, encryptedBytes);
  }

  @override
  Future<void> discardPendingPayload({
    required ChatPayloadTargetKind targetKind,
    required String targetId,
    required String messageId,
  }) {
    return messaging.discardPendingPayload(
      targetKind: targetKind,
      targetId: targetId,
      messageId: messageId,
    );
  }

  @override
  Future<void> sendDeleteMessage(String peerId, String messageId) =>
      messaging.sendDeleteMessage(peerId, messageId);

  @override
  Future<void> sendPlainControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) {
    return messaging.sendPlainControlMessage(peerId, kind: kind, text: text);
  }

  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) {
    return messaging.sendControlMessage(peerId, kind: kind, text: text);
  }

  @override
  Future<void> sendFile(
    String peerId, {
    required String messageId,
    required String fileName,
    Uint8List? fileBytes,
    String? filePath,
    required int totalBytes,
    String? mimeType,
    String? replyToMessageId,
    String? replyToSenderPeerId,
    String? replyToSenderLabel,
    String? replyToTextPreview,
    String? replyToKind,
    required bool Function() isCancelled,
    required void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })
    onProgress,
  }) {
    return messaging.sendFile(
      peerId,
      messageId: messageId,
      fileName: fileName,
      fileBytes: fileBytes,
      filePath: filePath,
      totalBytes: totalBytes,
      mimeType: mimeType,
      replyToMessageId: replyToMessageId,
      replyToSenderPeerId: replyToSenderPeerId,
      replyToSenderLabel: replyToSenderLabel,
      replyToTextPreview: replyToTextPreview,
      replyToKind: replyToKind,
      isCancelled: isCancelled,
      onProgress: onProgress,
    );
  }

  @override
  Future<void> sendAccountMembershipUpdatePushEvent({
    required String directPeerId,
    required AccountMembershipUpdatePayload update,
  }) {
    return network.sendAccountMembershipUpdatePushEvent(
      directPeerId: directPeerId,
      update: update,
    );
  }

  @override
  Future<void> connectToPeer(String peerId) => network.connectToPeer(peerId);
  @override
  List<String> get bootstrapServers => network.bootstrapServers;
  @override
  List<String> get relayServers => network.relayServers;
  @override
  List<RelayServerStatus> get relayServerStatuses =>
      network.relayServerStatuses;
  @override
  List<TurnServerConfig> get turnServers => network.turnServers;
  @override
  List<String> get connectedBootstrapServers =>
      network.connectedBootstrapServers;
  @override
  bool? turnServerHealthy(String url) => network.turnServerHealthy(url);
  @override
  TurnAllocator get turnAllocator => network.turnAllocator;
  @override
  String? get activeBootstrapServer => network.activeBootstrapServer;
  @override
  SignalingConnectionStatus get bootstrapConnectionStatus =>
      network.bootstrapConnectionStatus;
  @override
  Stream<SignalingConnectionStatus> get bootstrapConnectionStatusStream =>
      network.bootstrapConnectionStatusStream;
  @override
  String? get bootstrapLastError => network.bootstrapLastError;
  @override
  Stream<String?> get bootstrapLastErrorStream =>
      network.bootstrapLastErrorStream;
  @override
  Stream<List<String>> get discoveredPeersStream =>
      network.discoveredPeersStream;
  @override
  Stream<PeerPresenceUpdate> get peerPresenceStream =>
      network.peerPresenceStream;
  @override
  bool isPeerOnline(String peerId) => network.isPeerOnline(peerId);
  @override
  DateTime? peerLastSeenAt(String peerId) => network.peerLastSeenAt(peerId);
  @override
  Future<void> addBootstrapServer(String endpoint) =>
      network.addBootstrapServer(endpoint);
  @override
  Future<void> removeBootstrapServer(String endpoint) =>
      network.removeBootstrapServer(endpoint);
  @override
  Future<void> configureBootstrapServers(List<String> endpoints) =>
      network.configureBootstrapServers(endpoints);
  @override
  Future<void> addRelayServer(String endpoint) =>
      network.addRelayServer(endpoint);
  @override
  Future<void> removeRelayServer(String endpoint) =>
      network.removeRelayServer(endpoint);
  @override
  Future<void> configureRelayServers(List<String> endpoints) =>
      network.configureRelayServers(endpoints);
  @override
  Future<void> configureTurnServers(List<TurnServerConfig> servers) =>
      network.configureTurnServers(servers);
  @override
  Future<void> updateFcmToken(String? token) => network.updateFcmToken(token);
  @override
  Future<void> registerPushDeviceToken(String? token, {bool force = false}) =>
      network.registerPushDeviceToken(token, force: force);
  @override
  Future<void> syncPushDeviceState({
    required String reason,
    bool forceRegister = false,
    bool forcePolicy = true,
  }) {
    return network.syncPushDeviceState(
      reason: reason,
      forceRegister: forceRegister,
      forcePolicy: forcePolicy,
    );
  }

  @override
  Future<void> unregisterPushDeviceToken(String token) =>
      network.unregisterPushDeviceToken(token);
  @override
  Future<void> registerVoipDeviceToken(String token) =>
      network.registerVoipDeviceToken(token);
  @override
  Future<void> unregisterVoipDeviceToken(String token) =>
      network.unregisterVoipDeviceToken(token);
  @override
  Future<void> syncPushAccessPolicy({
    required String reason,
    bool force = false,
  }) {
    return network.syncPushAccessPolicy(reason: reason, force: force);
  }

  @override
  Future<void> retryPendingPushAccessPolicySync({required String reason}) =>
      network.retryPendingPushAccessPolicySync(reason: reason);
  @override
  Future<void> retryPendingPushDeviceStateSync({required String reason}) =>
      network.retryPendingPushDeviceStateSync(reason: reason);
  @override
  Future<void> sendGroupPushEvent({
    required String groupId,
    required String messageId,
    required List<String> recipientUserIds,
    List<String>? relayServers,
    String? notificationType,
    String? relayServerId,
    String? relayScopeKind,
    String? relayBlobId,
    String? relayMessageId,
    int? keyVersion,
  }) {
    return network.sendGroupPushEvent(
      groupId: groupId,
      messageId: messageId,
      recipientUserIds: recipientUserIds,
      relayServers: relayServers,
      notificationType: notificationType,
      keyVersion: keyVersion,
      relayServerId: relayServerId,
      relayScopeKind: relayScopeKind,
      relayBlobId: relayBlobId,
      relayMessageId: relayMessageId,
    );
  }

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
  }) {
    return network.sendDirectPushEvent(
      directPeerId: directPeerId,
      messageId: messageId,
      relayServers: relayServers,
      notificationType: notificationType,
      relayServerId: relayServerId,
      relayScopeKind: relayScopeKind,
      relayBlobId: relayBlobId,
      relayMessageId: relayMessageId,
      data: data,
    );
  }

  @override
  Future<int> pollRelay({List<String>? relayServers}) =>
      network.pollRelay(relayServers: relayServers);

  @override
  CallState get callState => calls.callState;
  @override
  Stream<CallState> get callStateStream => calls.callStateStream;
  @override
  Future<void> startCall(String peerId) => calls.startCall(peerId);
  @override
  Future<void> startVideoCall(String peerId) => calls.startVideoCall(peerId);
  @override
  Future<void> acceptIncomingCall() => calls.acceptIncomingCall();
  @override
  Future<void> rejectIncomingCall() => calls.rejectIncomingCall();
  @override
  Future<void> endCall() => calls.endCall();
  @override
  Future<void> toggleCallMuted() => calls.toggleCallMuted();
  @override
  Future<void> toggleCallVideo() => calls.toggleCallVideo();
  @override
  Future<void> flipCallCamera() => calls.flipCallCamera();
  @override
  Future<void> setCallSpeakerOn(bool enabled) =>
      calls.setCallSpeakerOn(enabled);
  @override
  Future<void> presentIncomingCallFromPush({
    required String peerId,
    required String callId,
    CallMediaType mediaType = CallMediaType.audio,
  }) {
    return calls.presentIncomingCallFromPush(
      peerId: peerId,
      callId: callId,
      mediaType: mediaType,
    );
  }

  @override
  Future<void> endCallFromRemotePush({
    required String peerId,
    required String callId,
  }) {
    return calls.endCallFromRemotePush(peerId: peerId, callId: callId);
  }

  @override
  Stream<NetworkEvent> get messageEvents => events.messageEvents;
  @override
  NetworkEventHandlerRegistration addMessageEventHandler(
    NetworkEventHandler handler,
  ) {
    return events.addMessageEventHandler(handler);
  }

  @override
  Stream<String> get peerConnectedStream => events.peerConnectedStream;
  @override
  Stream<String> get peerDisconnectedStream => events.peerDisconnectedStream;
}
