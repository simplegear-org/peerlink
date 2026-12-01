// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/core/firebase/firebase_messaging_service.dart';
import 'package:peerlink/core/firebase/firebase_push_callback_registry.dart';
import 'package:peerlink/core/firebase/firebase_push_payload.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/moderation_policy_service.dart';

typedef AppExternalInteractionGate = bool Function(String label);
typedef AppOpenedPushDropper =
    bool Function(FirebasePushPayload payload, {required String source});
typedef AppGroupMembersPushHandler =
    Future<void> Function(Map<String, dynamic> payload, {String? sourcePeerId});
typedef AppModerationPolicyPushHandler =
    Future<void> Function(
      ModerationPolicySnapshot snapshot, {
      required String source,
    });
typedef AppCallRouteSync = Future<void> Function(CallState state);
typedef AppMissedCallsBadgeRefresh =
    Future<void> Function({required bool markSeen});
typedef AppDurableBadgeRefresh = Future<void> Function();
typedef AppOpenChatFromPush =
    Future<void> Function(FirebasePushPayload payload);

class AppPushCoordinator {
  AppPushCoordinator({
    required CallsApi calls,
    required BackgroundMessageSyncCoordinator messageSync,
    required AppGroupMembersPushHandler onGroupMembersUpdate,
    required AppModerationPolicyPushHandler onModerationPolicy,
    required AppExternalInteractionGate shouldDropExternalInteraction,
    required AppOpenedPushDropper shouldDropOpenedPush,
    required AppMissedCallsBadgeRefresh refreshMissedCallsBadge,
    required AppDurableBadgeRefresh refreshDurableBadge,
    Future<void> Function(String groupId)? reconcileGroupMessages,
    Future<void> Function(DateTime deadline)? drainGroupKeyAcknowledgements,
    void Function(String groupId)? refreshGroupKeyProjection,
    required AppCallRouteSync syncCallRoute,
    required bool Function() canHandleExternalInteraction,
    required void Function() showCallsTab,
    required void Function() showChatsTab,
    required AppOpenChatFromPush openChatFromPush,
  }) : _calls = calls,
       _messageSync = messageSync,
       _onGroupMembersUpdate = onGroupMembersUpdate,
       _onModerationPolicy = onModerationPolicy,
       _shouldDropExternalInteraction = shouldDropExternalInteraction,
       _shouldDropOpenedPush = shouldDropOpenedPush,
       _refreshMissedCallsBadge = refreshMissedCallsBadge,
       _refreshDurableBadge = refreshDurableBadge,
       _reconcileGroupMessages = reconcileGroupMessages,
       _drainGroupKeyAcknowledgements = drainGroupKeyAcknowledgements,
       _refreshGroupKeyProjection = refreshGroupKeyProjection,
       _syncCallRoute = syncCallRoute,
       _canHandleExternalInteraction = canHandleExternalInteraction,
       _showCallsTab = showCallsTab,
       _showChatsTab = showChatsTab,
       _openChatFromPush = openChatFromPush;

  final CallsApi _calls;
  final BackgroundMessageSyncCoordinator _messageSync;
  final AppGroupMembersPushHandler _onGroupMembersUpdate;
  final AppModerationPolicyPushHandler _onModerationPolicy;
  final AppExternalInteractionGate _shouldDropExternalInteraction;
  final AppOpenedPushDropper _shouldDropOpenedPush;
  final AppMissedCallsBadgeRefresh _refreshMissedCallsBadge;
  final AppDurableBadgeRefresh _refreshDurableBadge;
  final Future<void> Function(String groupId)? _reconcileGroupMessages;
  final Future<void> Function(DateTime deadline)?
  _drainGroupKeyAcknowledgements;
  final void Function(String groupId)? _refreshGroupKeyProjection;
  final AppCallRouteSync _syncCallRoute;
  final bool Function() _canHandleExternalInteraction;
  final void Function() _showCallsTab;
  final void Function() _showChatsTab;
  final AppOpenChatFromPush _openChatFromPush;
  bool _registered = false;

  void register() {
    if (_registered) {
      return;
    }
    _registered = true;
    FirebaseMessagingService.onGroupMembersUpdateFromPush =
        _handleGroupMembersUpdate;
    FirebaseMessagingService.onPushOpened = _handlePushOpened;
    FirebaseMessagingService.onBackgroundPush = _handleBackgroundPush;
    unawaited(FirebaseMessagingService.consumePendingBackgroundPushIfAny());
    FirebaseMessagingService.onModerationPolicyFromPush =
        _handleModerationPolicy;
  }

  void dispose() {
    if (!_registered) {
      return;
    }
    FirebaseMessagingService.onGroupMembersUpdateFromPush = null;
    FirebaseMessagingService.onModerationPolicyFromPush = null;
    FirebaseMessagingService.onPushOpened = null;
    FirebaseMessagingService.onBackgroundPush = null;
    _registered = false;
  }

  Future<void> _handleGroupMembersUpdate(
    Map<String, dynamic> payload, {
    String? sourcePeerId,
  }) {
    if (_shouldDropExternalInteraction('group_members_push')) {
      return Future<void>.value();
    }
    return _onGroupMembersUpdate(payload, sourcePeerId: sourcePeerId);
  }

  Future<void> _handleModerationPolicy(
    ModerationPolicySnapshot snapshot, {
    required String source,
  }) {
    return _onModerationPolicy(snapshot, source: source);
  }

  Future<void> _handleBackgroundPush(Map<String, dynamic> data) async {
    final payload = FirebasePushPayload.fromMap(data);
    final deadline =
        FirebasePushCallbackRegistry.backgroundDeadline ??
        DateTime.now().add(const Duration(seconds: 20));
    await _messageSync.requestSync(
      trigger: BackgroundMessageSyncTrigger.pushWakeup,
      relayServers: <String>{
        ...payload.relayServers,
        ...payload.availableRelayServers,
      }.toList(growable: false),
      retryForRelayVisibility:
          payload.isMessageWakeup || payload.isControlWakeup,
      deadline: deadline,
      cancellation: FirebasePushCallbackRegistry.backgroundCancellation,
      afterWakePoll: _drainGroupKeyAcknowledgements,
    );
    if (DateTime.now().isBefore(deadline) &&
        FirebasePushCallbackRegistry.backgroundCancellation?.isCancelled !=
            true) {
      await _refreshAfterMessageSync(payload);
    }
  }

  Future<void> _handlePushOpened(
    Map<String, dynamic> data, {
    required String source,
  }) async {
    if (_shouldDropExternalInteraction('push_open source=$source')) {
      return;
    }
    final pushPayload = FirebasePushPayload.fromMap(data);
    if (_shouldDropOpenedPush(pushPayload, source: source)) {
      return;
    }
    if (pushPayload.isCallEnd && pushPayload.hasPeerAndCallId) {
      await _calls.endCallFromRemotePush(
        peerId: pushPayload.callPeerId,
        callId: pushPayload.callId,
      );
      return;
    }
    if (pushPayload.isCallInvite) {
      if (pushPayload.hasPeerAndCallId) {
        await _calls.presentIncomingCallFromPush(
          peerId: pushPayload.callPeerId,
          callId: pushPayload.callId,
          mediaType: pushPayload.callMediaType,
        );
        if (!_canHandleExternalInteraction()) {
          return;
        }
        _showCallsTab();
        unawaited(_refreshMissedCallsBadge(markSeen: false));
        unawaited(_syncCallRoute(_calls.callState));
      }
      return;
    }
    await _pollRelayForOpenedPush(pushPayload, source: source);
    // Only the OS notification-open callback carries explicit user intent.
    // Native fallback may contain a delivery retained during startup.
    if (source != 'opened') {
      return;
    }
    if (pushPayload.isControlWakeup) {
      return;
    }
    if (pushPayload.isMessageWakeup) {
      await _openChatFromPush(pushPayload);
      return;
    }
    _showChatsTab();
  }

  Future<void> _pollRelayForOpenedPush(
    FirebasePushPayload pushPayload, {
    required String source,
  }) async {
    final hintedRelayServers = <String>{
      ...pushPayload.relayServers,
      ...pushPayload.availableRelayServers,
    }.toList(growable: false)..sort();
    AppFileLogger.log(
      '[app_push] push relay poll start type=${pushPayload.type} '
      'source=$source group=${pushPayload.groupId} '
      'relayMessage=${pushPayload.relayMessageId} '
      'hints=${hintedRelayServers.length} hintServers=$hintedRelayServers',
      name: 'app_push',
    );
    await _messageSync.requestSync(
      trigger: source == 'foreground'
          ? BackgroundMessageSyncTrigger.foregroundPush
          : BackgroundMessageSyncTrigger.pushWakeup,
      relayServers: hintedRelayServers,
      retryForRelayVisibility:
          source != 'foreground' && pushPayload.isMessageWakeup,
    );
    await _refreshAfterMessageSync(pushPayload);
  }

  Future<void> _refreshAfterMessageSync(FirebasePushPayload payload) async {
    if (payload.isControlWakeup) {
      if (payload.groupId.isNotEmpty && payload.groupKeyVersionHint != null) {
        _refreshGroupKeyProjection?.call(payload.groupId);
      }
      return;
    }
    if (payload.isMessageWakeup && payload.groupId.isNotEmpty) {
      try {
        await _reconcileGroupMessages?.call(payload.groupId);
      } catch (_) {
        // Chat history records the classified failure. Badge refresh and any
        // explicit notification-open action still proceed.
      }
    }
    await _refreshDurableBadge();
  }
}
