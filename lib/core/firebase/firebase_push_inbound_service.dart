// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import '../notification/notification_service.dart';

import '../notification/app_badge_service.dart';
import 'firebase_push_payload.dart';
import 'firebase_push_servers_merge_orchestrator.dart';
import '../runtime/peer_access_control_service.dart';
import '../calls/call_invite_freshness_policy.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';
import 'package:peerlink/features/profile/application/peer_display_name_service.dart';
import 'package:peerlink/features/profile/infrastructure/stored_peer_display_names.dart';
import '../runtime/moderation_policy_service.dart';
import '../runtime/storage_service.dart';
import '../security/identity_service.dart';
import '../push/push_api_client.dart';
import '../push/push_delivery_check_service.dart';
import 'firebase_push_payload_processor.dart';
import 'firebase_push_presentation_handler.dart';

class FirebasePushInboundService {
  late final PeerDisplayNameService _displayNames =
      StoredPeerDisplayNames.create(_storage);
  FirebasePushInboundService({
    FirebasePushPayloadProcessor? payloadProcessor,
    required StorageService storage,
    AndroidCallNotificationService callNotifications =
        const AndroidCallNotificationService(),
    Future<bool> Function(Map<String, dynamic> data)? selfCheckConsumer,
  }) : _storage = storage,
       _callNotifications = callNotifications {
    final processor =
        payloadProcessor ??
        FirebasePushPayloadProcessor(
          storage: storage,
          moderationPolicyService: ModerationPolicyService.forStorage(storage),
        );
    _payloadProcessor = processor;
    _selfCheckConsumer = selfCheckConsumer ?? _consumeSelfCheck;
    _presentationHandler = FirebasePushPresentationHandler(
      payloadProcessor: processor,
      storage: storage,
      selfCheckConsumer: _selfCheckConsumer,
    );
    _appBadgeService = AppBadgeService(storage: storage);
  }

  late final FirebasePushPayloadProcessor _payloadProcessor;
  late final FirebasePushPresentationHandler _presentationHandler;
  late final AppBadgeService _appBadgeService;
  late final Future<bool> Function(Map<String, dynamic> data)
  _selfCheckConsumer;
  final StorageService _storage;
  final AndroidCallNotificationService _callNotifications;

  Future<void> configureForegroundPresentation(FirebaseMessaging messaging) {
    return _presentationHandler.configureForegroundPresentation(messaging);
  }

  Future<void> handleBackgroundMessage(
    RemoteMessage message, {
    bool presentNotification = true,
    bool applyBadgeHint = true,
  }) async {
    if (await _selfCheckConsumer(message.data)) {
      return;
    }
    _payloadProcessor.logIncomingPush(message, source: 'background');
    final payload = FirebasePushPayload.fromMap(message.data);
    if (payload.isCallEnd && payload.hasPeerAndCallId) {
      await _handleCallEnd(payload);
      return;
    }

    final moderation = await _payloadProcessor.applyModerationGate(
      message.data,
      source: 'background',
    );
    if (moderation.shouldDropBecauseBanned) {
      return;
    }
    if (payload.isCallInvite) {
      if (!payload.hasPeerAndCallId ||
          await PeerAccessControlService.forStorage(
                _storage,
              ).evaluateIncomingPersisted(
                peerId: payload.callPeerId,
                type: IncomingInteractionType.call,
              ) !=
              IncomingInteractionDecision.allow) {
        return;
      }
      if (const CallInviteFreshnessPolicy(
        maxAge: CallInviteFreshnessPolicy.ringingWindow,
      ).isExpired(payload.callId)) {
        if (defaultTargetPlatform == TargetPlatform.android) {
          await CallLogRepository(storage: _storage).recordExpiredIncomingCall(
            peerId: payload.callPeerId,
            callId: payload.callId,
            contactName: _displayNames.displayNameFor(
              payload.callPeerId,
              compact: false,
            ),
          );
          NotificationService.instance.configureStorage(_storage);
          await _appBadgeService.syncFromStorage();
        }
        return;
      }
      await FirebasePushServersMergeOrchestrator(
        settings: _storage.getSettings(),
      ).applyIfPresent(message.data, source: 'background_call');
      final callerName = _displayNames.displayNameFor(
        payload.callPeerId,
        compact: false,
      );
      if (defaultTargetPlatform == TargetPlatform.android &&
          !await CallLogRepository(storage: _storage).rememberIncomingPush(
            peerId: payload.callPeerId,
            callId: payload.callId,
            contactName: callerName,
          )) {
        NotificationService.instance.configureStorage(_storage);
        await _appBadgeService.syncFromStorage();
        return;
      }
      await _callNotifications.showIncomingCall(
        peerId: payload.callPeerId,
        callId: payload.callId,
        isVideo: payload.isVideoCall,
        callerName: callerName,
      );
      return;
    }

    await _payloadProcessor.applyAccountMembershipUpdateFromPush(
      message.data,
      source: 'background',
    );
    await _payloadProcessor.applyGroupMembersUpdateFromPush(
      message.data,
      source: 'background',
    );
    if (presentNotification) {
      await _presentationHandler.showNotificationFromPush(
        message,
        moderationPolicyAlreadyApplied: moderation.isModerationPolicy,
      );
    }
    if (applyBadgeHint) {
      await _appBadgeService.applyBackgroundPushHint(message.data);
    }
  }

  Future<bool> _consumeSelfCheck(Map<String, dynamic> data) async {
    if (data['type']?.toString() != 'push_self_check_v1') return false;
    final identity = IdentityService(
      keyStore: SecureIdentityKeyStore(secrets: _storage.secretStore),
    );
    await identity.initialize();
    return PushDeliveryCheckService(
      identity: identity,
      storage: _storage,
      api: PushApiClient(),
    ).consume(data);
  }

  Future<void> handleForegroundMessage(RemoteMessage message) async {
    if (await _selfCheckConsumer(message.data)) {
      return;
    }
    final payload = FirebasePushPayload.fromMap(message.data);
    if (defaultTargetPlatform == TargetPlatform.android &&
        payload.isCallEnd &&
        payload.hasPeerAndCallId) {
      await _handleCallEnd(payload);
    }
    await _presentationHandler.handleForegroundMessage(message);
  }

  Future<void> _handleCallEnd(FirebasePushPayload payload) async {
    await _callNotifications.cancelIncomingCall(payload.callId);
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await CallLogRepository(
      storage: _storage,
    ).finishIncomingPush(peerId: payload.callPeerId, callId: payload.callId);
    NotificationService.instance.configureStorage(_storage);
    await _appBadgeService.syncFromStorage();
  }

  Future<void> handleOpenedMessage(RemoteMessage message) {
    return _presentationHandler.handleOpenedMessage(message);
  }

  Future<void> handleInitialOpen(FirebaseMessaging messaging) {
    return _presentationHandler.handleInitialOpen(messaging);
  }

  Future<void> handlePendingIosPushFallback() {
    return _presentationHandler.handlePendingIosPushFallback();
  }

  Future<void> handlePendingIosBackgroundPush() {
    return _presentationHandler.handlePendingIosBackgroundPush();
  }
}
