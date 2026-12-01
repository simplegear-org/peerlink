// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';

import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'dart:async';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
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

/// Optional network operations fail explicitly until the foreground runtime binds.
class NetworkNotReady implements Exception {
  const NetworkNotReady();
  @override
  String toString() => 'Network capabilities are not ready';
}

class LateBoundPort<T> {
  T? _target;
  bool get isBound => _target != null;
  T get target => _target ?? (throw const NetworkNotReady());
  void bind(T value) {
    if (_target != null) return;
    _target = value;
  }

  void detach() => _target = null;
}

class LateBoundIdentityPort extends LateBoundPort<IdentityApi>
    implements IdentityApi {
  LateBoundIdentityPort(this.local);
  final IdentityService local;
  @override
  String get peerId => local.nodeId;
  @override
  String get accountId => local.accountId;
  @override
  String get activeAccountId => local.activeAccountId;
  @override
  String get homeAccountId => local.homeAccountId;
  @override
  String get deviceId => local.deviceId;
  @override
  AccountIdentity get accountIdentity => local.accountIdentity;
  @override
  String? get endpointId => local.endpointId;
  @override
  String? get fcmTokenHash => local.fcmTokenHash;
  @override
  Map<String, dynamic> get identityBundleV3Json => local.identityBundleV3Json;

  @override
  Future<String> signInviteManifest(Map<String, dynamic> manifest) async =>
      local.signInviteManifest(manifest);

  @override
  Future<bool> trustPeerIdentityBundleV3(
    Map<String, dynamic> bundle, {
    String? expectedPeerId,
  }) async {
    return target.trustPeerIdentityBundleV3(
      bundle,
      expectedPeerId: expectedPeerId,
    );
  }

  @override
  Future<AccountIdentity> mergeAccountIdentity(
    AccountIdentity incoming,
  ) async => target.mergeAccountIdentity(incoming);

  @override
  Future<AccountIdentity> resetToNewLocalAccount() async =>
      target.resetToNewLocalAccount();

  @override
  Future<void> clearPersistedIdentity({
    required bool preserveDeviceKeys,
  }) async =>
      target.clearPersistedIdentity(preserveDeviceKeys: preserveDeviceKeys);

  @override
  Future<AccountIdentity> issueApprovedPairingAccountIdentity({
    required AccountDeviceIdentity requestedDevice,
    required String sessionId,
  }) async {
    return target.issueApprovedPairingAccountIdentity(
      requestedDevice: requestedDevice,
      sessionId: sessionId,
    );
  }

  @override
  Future<AccountIdentity> applyApprovedPairingAccountIdentity({
    required AccountIdentity incoming,
    required String expectedSessionId,
    required String expectedAccountId,
  }) async {
    return target.applyApprovedPairingAccountIdentity(
      incoming: incoming,
      expectedSessionId: expectedSessionId,
      expectedAccountId: expectedAccountId,
    );
  }

  @override
  Future<AccountIdentity> issueRevokedAccountIdentity({
    required Iterable<String> revokedDeviceIds,
  }) async {
    return target.issueRevokedAccountIdentity(
      revokedDeviceIds: revokedDeviceIds,
    );
  }

  @override
  Future<String> signAccountMembershipUpdate({
    required AccountIdentity identity,
    required String action,
    required Iterable<String> affectedDeviceIds,
    required int updatedAtMs,
  }) async {
    return target.signAccountMembershipUpdate(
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
  }) async {
    return target.applyAccountMembershipUpdate(
      incoming: incoming,
      actorDeviceId: actorDeviceId,
      action: action,
      affectedDeviceIds: affectedDeviceIds,
      updatedAtMs: updatedAtMs,
      signature: signature,
    );
  }
}

class LateBoundModerationPort extends LateBoundPort<ModerationApi>
    implements ModerationApi {
  @override
  Future<void> submitModerationReport(Map<String, dynamic> report) async =>
      target.submitModerationReport(report);

  @override
  Future<void> submitModerationAppeal(String text) async =>
      target.submitModerationAppeal(text);

  @override
  Future<Map<String, dynamic>?> fetchModerationStatus() async =>
      target.fetchModerationStatus();
}

class LateBoundMessagingPort extends LateBoundPort<MessagingApi>
    implements MessagingApi {
  @override
  Future<List<Map<String, dynamic>>> issueRelayGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  }) async => target.issueRelayGroupAdminDelegations(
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
  }) async {
    return target.sendPayload(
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
  }) async {
    return target.updateRelayGroupMembers(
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
  }) async {
    return target.uploadBlob(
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
  }) async => target.uploadBlobWithReceipt(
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
  }) async {
    return target.downloadBlob(
      blobId,
      relayServers: relayServers,
      onProgress: onProgress,
    );
  }

  @override
  Future<Uint8List> encryptDirectBytes(
    String peerId,
    Uint8List plainBytes,
  ) async => target.encryptDirectBytes(peerId, plainBytes);

  @override
  Future<Uint8List> decryptDirectBytes(
    String peerId,
    Uint8List encryptedBytes,
  ) async {
    return target.decryptDirectBytes(peerId, encryptedBytes);
  }

  @override
  Future<void> discardPendingPayload({
    required ChatPayloadTargetKind targetKind,
    required String targetId,
    required String messageId,
  }) async {
    return target.discardPendingPayload(
      targetKind: targetKind,
      targetId: targetId,
      messageId: messageId,
    );
  }

  @override
  Future<void> sendDeleteMessage(String peerId, String messageId) async =>
      target.sendDeleteMessage(peerId, messageId);

  @override
  Future<void> sendPlainControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    return target.sendPlainControlMessage(peerId, kind: kind, text: text);
  }

  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    return target.sendControlMessage(peerId, kind: kind, text: text);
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
  }) async {
    return target.sendFile(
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
}

class LateBoundNetworkPort extends LateBoundPort<NetworkApi>
    implements NetworkApi, PresenceApi {
  Future<void> syncAccessPolicyIfBound({
    required String reason,
    bool force = false,
  }) async {
    if (!isBound) return;
    try {
      await syncPushAccessPolicy(reason: reason, force: force);
    } catch (error, stackTrace) {
      AppFileLogger.log(
        'Deferred access-policy sync failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> syncDeviceStateIfBound(String reason) async {
    if (!isBound) return;
    try {
      await syncPushDeviceState(reason: reason, forcePolicy: true);
    } catch (error, stackTrace) {
      AppFileLogger.log(
        'Deferred device-state sync failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  final _presence = StreamController<PeerPresenceUpdate>.broadcast();
  final _bootstrapStatus =
      StreamController<SignalingConnectionStatus>.broadcast();
  final _bootstrapError = StreamController<String?>.broadcast();
  final _discovered = StreamController<List<String>>.broadcast();
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  @override
  void bind(NetworkApi value) {
    if (isBound) return;
    super.bind(value);
    _subscriptions.add(value.peerPresenceStream.listen(_presence.add));
    _subscriptions.add(
      value.bootstrapConnectionStatusStream.listen(_bootstrapStatus.add),
    );
    _subscriptions.add(
      value.bootstrapLastErrorStream.listen(_bootstrapError.add),
    );
    _subscriptions.add(value.discoveredPeersStream.listen(_discovered.add));
    _bootstrapStatus.add(value.bootstrapConnectionStatus);
    _bootstrapError.add(value.bootstrapLastError);
  }

  Future<void> dispose() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    detach();
    await _presence.close();
    await _bootstrapStatus.close();
    await _bootstrapError.close();
    await _discovered.close();
  }

  @override
  Future<void> sendAccountMembershipUpdatePushEvent({
    required String directPeerId,
    required AccountMembershipUpdatePayload update,
  }) async {
    return target.sendAccountMembershipUpdatePushEvent(
      directPeerId: directPeerId,
      update: update,
    );
  }

  @override
  Future<void> connectToPeer(String peerId) async =>
      target.connectToPeer(peerId);
  @override
  List<String> get bootstrapServers =>
      isBound ? target.bootstrapServers : const <String>[];
  @override
  List<String> get relayServers =>
      isBound ? target.relayServers : const <String>[];
  @override
  List<RelayServerStatus> get relayServerStatuses =>
      isBound ? target.relayServerStatuses : const <RelayServerStatus>[];
  @override
  List<TurnServerConfig> get turnServers =>
      isBound ? target.turnServers : const <TurnServerConfig>[];
  @override
  List<String> get connectedBootstrapServers =>
      isBound ? target.connectedBootstrapServers : const <String>[];
  @override
  bool? turnServerHealthy(String url) =>
      isBound ? target.turnServerHealthy(url) : null;
  @override
  TurnAllocator get turnAllocator => target.turnAllocator;
  @override
  String? get activeBootstrapServer =>
      isBound ? target.activeBootstrapServer : null;
  @override
  SignalingConnectionStatus get bootstrapConnectionStatus => isBound
      ? target.bootstrapConnectionStatus
      : SignalingConnectionStatus.disconnected;
  @override
  Stream<SignalingConnectionStatus> get bootstrapConnectionStatusStream =>
      _bootstrapStatus.stream;
  @override
  String? get bootstrapLastError => isBound ? target.bootstrapLastError : null;
  @override
  Stream<String?> get bootstrapLastErrorStream => _bootstrapError.stream;
  @override
  Stream<List<String>> get discoveredPeersStream => _discovered.stream;
  @override
  Stream<PeerPresenceUpdate> get peerPresenceStream => _presence.stream;
  @override
  bool isPeerOnline(String peerId) => isBound && target.isPeerOnline(peerId);
  @override
  DateTime? peerLastSeenAt(String peerId) =>
      isBound ? target.peerLastSeenAt(peerId) : null;
  @override
  Future<void> addBootstrapServer(String endpoint) async =>
      target.addBootstrapServer(endpoint);
  @override
  Future<void> removeBootstrapServer(String endpoint) async =>
      target.removeBootstrapServer(endpoint);
  @override
  Future<void> configureBootstrapServers(List<String> endpoints) async =>
      target.configureBootstrapServers(endpoints);
  @override
  Future<void> addRelayServer(String endpoint) async =>
      target.addRelayServer(endpoint);
  @override
  Future<void> removeRelayServer(String endpoint) async =>
      target.removeRelayServer(endpoint);
  @override
  Future<void> configureRelayServers(List<String> endpoints) async =>
      target.configureRelayServers(endpoints);
  @override
  Future<void> configureTurnServers(List<TurnServerConfig> servers) async =>
      target.configureTurnServers(servers);
  @override
  Future<void> updateFcmToken(String? token) async =>
      target.updateFcmToken(token);
  @override
  Future<void> registerPushDeviceToken(
    String? token, {
    bool force = false,
  }) async => target.registerPushDeviceToken(token, force: force);
  @override
  Future<void> syncPushDeviceState({
    required String reason,
    bool forceRegister = false,
    bool forcePolicy = true,
  }) async {
    return target.syncPushDeviceState(
      reason: reason,
      forceRegister: forceRegister,
      forcePolicy: forcePolicy,
    );
  }

  @override
  Future<void> unregisterPushDeviceToken(String token) async =>
      target.unregisterPushDeviceToken(token);
  @override
  Future<void> registerVoipDeviceToken(String token) async =>
      target.registerVoipDeviceToken(token);
  @override
  Future<void> unregisterVoipDeviceToken(String token) async =>
      target.unregisterVoipDeviceToken(token);
  @override
  Future<void> syncPushAccessPolicy({
    required String reason,
    bool force = false,
  }) async {
    return target.syncPushAccessPolicy(reason: reason, force: force);
  }

  @override
  Future<void> retryPendingPushAccessPolicySync({
    required String reason,
  }) async => target.retryPendingPushAccessPolicySync(reason: reason);
  @override
  Future<void> retryPendingPushDeviceStateSync({
    required String reason,
  }) async => target.retryPendingPushDeviceStateSync(reason: reason);
  @override
  Future<void> sendGroupPushEvent({
    required String groupId,
    int? keyVersion,
    required String messageId,
    required List<String> recipientUserIds,
    List<String>? relayServers,
    String? notificationType,
    String? relayServerId,
    String? relayScopeKind,
    String? relayBlobId,
    String? relayMessageId,
  }) async {
    return target.sendGroupPushEvent(
      groupId: groupId,
      keyVersion: keyVersion,
      messageId: messageId,
      recipientUserIds: recipientUserIds,
      relayServers: relayServers,
      notificationType: notificationType,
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
  }) async {
    return target.sendDirectPushEvent(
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
  Future<int> pollRelay({List<String>? relayServers}) async => isBound
      ? target.pollRelay(relayServers: relayServers)
      : Future<int>.value(0);
}

class LateBoundCallsPort extends LateBoundPort<CallsApi> implements CallsApi {
  final _states = StreamController<CallState>.broadcast();
  StreamSubscription<CallState>? _subscription;
  @override
  void bind(CallsApi value) {
    if (isBound) return;
    super.bind(value);
    _subscription = value.callStateStream.listen(_states.add);
    _states.add(value.callState);
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    detach();
    await _states.close();
  }

  @override
  CallState get callState => isBound ? target.callState : CallState.idle;
  @override
  Stream<CallState> get callStateStream => _states.stream;
  @override
  Future<void> startCall(String peerId) async => target.startCall(peerId);
  @override
  Future<void> startVideoCall(String peerId) async =>
      target.startVideoCall(peerId);
  @override
  Future<void> acceptIncomingCall() async => target.acceptIncomingCall();
  @override
  Future<void> rejectIncomingCall() async => target.rejectIncomingCall();
  @override
  Future<void> endCall() async => target.endCall();
  @override
  Future<void> toggleCallMuted() async => target.toggleCallMuted();
  @override
  Future<void> toggleCallVideo() async => target.toggleCallVideo();
  @override
  Future<void> flipCallCamera() async => target.flipCallCamera();
  @override
  Future<void> setCallSpeakerOn(bool enabled) async =>
      target.setCallSpeakerOn(enabled);
  @override
  Future<void> presentIncomingCallFromPush({
    required String peerId,
    required String callId,
    CallMediaType mediaType = CallMediaType.audio,
  }) async {
    return target.presentIncomingCallFromPush(
      peerId: peerId,
      callId: callId,
      mediaType: mediaType,
    );
  }

  @override
  Future<void> endCallFromRemotePush({
    required String peerId,
    required String callId,
  }) async {
    return target.endCallFromRemotePush(peerId: peerId, callId: callId);
  }
}

class LateBoundEventsPort extends LateBoundPort<RuntimeEventsApi>
    implements RuntimeEventsApi {
  final _bus = NetworkEventBus();
  final _connected = StreamController<String>.broadcast();
  final _disconnected = StreamController<String>.broadcast();
  final List<StreamSubscription<String>> _subscriptions = [];
  NetworkEventHandlerRegistration? _registration;
  final _handling = <Future<bool>>{};
  @override
  void bind(RuntimeEventsApi value) {
    if (isBound) return;
    super.bind(value);
    _registration = value.addMessageEventHandler((event) async {
      final handling = _bus.emitAndWait(event);
      _handling.add(handling);
      try {
        await handling;
      } finally {
        _handling.remove(handling);
      }
    });
    _subscriptions.add(value.peerConnectedStream.listen(_connected.add));
    _subscriptions.add(value.peerDisconnectedStream.listen(_disconnected.add));
  }

  Future<void> dispose() async {
    await _registration?.cancel();
    await Future.wait(_handling).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      AppFileLogger.log(
        'Inbound handling failed during detach',
        error: error,
        stackTrace: stackTrace,
      );
      return <bool>[];
    });
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    detach();
    await _bus.dispose();
    await _connected.close();
    await _disconnected.close();
  }

  @override
  Stream<NetworkEvent> get messageEvents => _bus.on<NetworkEvent>();
  @override
  NetworkEventHandlerRegistration addMessageEventHandler(
    NetworkEventHandler handler,
  ) {
    return _bus.addAwaitableHandler(handler);
  }

  @override
  Stream<String> get peerConnectedStream => _connected.stream;
  @override
  Stream<String> get peerDisconnectedStream => _disconnected.stream;
}
