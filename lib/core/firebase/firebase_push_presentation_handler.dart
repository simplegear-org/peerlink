// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;
import 'dart:io' show Platform;

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../messaging/inbound_execution.dart';
import '../notification/notification_service.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/peer_access_control_service.dart';
import '../runtime/storage_service.dart';
import '../runtime/structured_diagnostic.dart';
import 'firebase_push_callback_registry.dart';
import 'firebase_push_payload.dart';
import 'firebase_push_payload_processor.dart';
import 'firebase_push_servers_merge_orchestrator.dart';

class FirebasePushPresentationHandler {
  FirebasePushPresentationHandler({
    required FirebasePushPayloadProcessor payloadProcessor,
    required StorageService storage,
    Future<bool> Function(Map<String, dynamic> data)? selfCheckConsumer,
  }) : _payloadProcessor = payloadProcessor,
       _accessControl = PeerAccessControlService.forStorage(storage),
       _serversMergeOrchestrator = FirebasePushServersMergeOrchestrator(
         settings: storage.getSettings(),
       ),
       _selfCheckConsumer = selfCheckConsumer {
    _configureIosPushPayloadCallbacks();
  }

  static const MethodChannel _iosPushPayloadMethodChannel = MethodChannel(
    'peerlink/push_payload/methods',
  );
  static FirebasePushPresentationHandler? _iosPushPayloadHandler;
  static const _runnerDeadlineKey = 'peerlink_runner_deadline_ms';
  static const _runnerWakeTokenKey = 'peerlink_runner_wake_token';
  static const int _recentPushPayloadLimit = 64;
  static const Duration _recentPushPayloadTtl = Duration(minutes: 2);
  static final Map<String, DateTime> _recentPushPayloadKeys =
      <String, DateTime>{};

  final FirebasePushPayloadProcessor _payloadProcessor;
  final PeerAccessControlService _accessControl;
  final FirebasePushServersMergeOrchestrator _serversMergeOrchestrator;
  final Future<bool> Function(Map<String, dynamic> data)? _selfCheckConsumer;
  final _iosWakes = <String, InboundCancellation>{};

  void _configureIosPushPayloadCallbacks() {
    _iosPushPayloadHandler = this;
    _iosPushPayloadMethodChannel.setMethodCallHandler((call) async {
      if (call.method == 'backgroundPushPayloadAvailable') {
        final handler = _iosPushPayloadHandler;
        final arguments = call.arguments;
        if (handler == null) {
          throw MissingPluginException('Runner wake unavailable');
        }
        if (arguments is String) {
          await handler.handlePendingIosBackgroundPush(payloadJson: arguments);
          return;
        }
        if (arguments is! Map ||
            arguments['token'] is! String ||
            arguments['deadlineMs'] is! int ||
            arguments['payload'] is! String) {
          throw const FormatException('Invalid Runner wake');
        }
        final token = arguments['token'] as String;
        await handler._withIosWake(
          token,
          (cancellation) => handler.handlePendingIosBackgroundPush(
            payloadJson: arguments['payload'] as String,
            deadline: DateTime.fromMillisecondsSinceEpoch(
              arguments['deadlineMs'] as int,
            ),
            cancellation: cancellation,
          ),
        );
        return;
      }
      if (call.method == 'backgroundPushExpired') {
        _iosPushPayloadHandler?._iosWakes[call.arguments]?.cancel(
          DiagnosticReason.backgroundNativeExpiration,
        );
        return;
      }
      if (call.method != 'pushPayloadAvailable') {
        throw MissingPluginException('Unknown method ${call.method}');
      }
      await _iosPushPayloadHandler?.handlePendingIosPushFallback();
    });
  }

  Future<void> configureForegroundPresentation(
    FirebaseMessaging messaging,
  ) async {
    await messaging.setForegroundNotificationPresentationOptions(
      alert: false,
      badge: false,
      sound: false,
    );
  }

  Future<void> handleForegroundMessage(RemoteMessage message) async {
    if (!kIsWeb &&
        Platform.isIOS &&
        message.data.containsKey(_runnerDeadlineKey)) {
      await handleIosBackgroundMessage(message.data);
      return;
    }
    if (await _consumeSelfCheckIfPresent(message.data)) {
      return;
    }
    developer.log(
      '[fcm] foreground message id=${message.messageId}',
      name: 'FirebaseMessagingService',
    );
    _payloadProcessor.logIncomingPush(message, source: 'foreground');
    if (_shouldSkipDuplicatePush(message.data, source: 'foreground')) {
      return;
    }
    final moderation = await _payloadProcessor.applyModerationGate(
      message.data,
      source: 'foreground',
    );
    if (moderation.shouldStopRegularHandling) {
      return;
    }
    if (_shouldDropForAccessControl(message.data, source: 'foreground')) {
      return;
    }
    await _applyPushSideEffects(message.data, source: 'foreground');
    if (FirebasePushPayload.fromMap(message.data).isInternalControl) {
      developer.log(
        'push presentation suppressed reason=internal_control source=foreground',
        name: 'FirebaseMessagingService',
      );
      return;
    }
    await FirebasePushCallbackRegistry.emitPushOpened(
      Map<String, dynamic>.from(message.data),
      source: 'foreground',
    );
  }

  Future<void> handleOpenedMessage(RemoteMessage message) async {
    if (!kIsWeb &&
        Platform.isIOS &&
        message.data.containsKey(_runnerDeadlineKey)) {
      return;
    }
    if (await _consumeSelfCheckIfPresent(message.data)) {
      return;
    }
    developer.log(
      '[fcm] opened message id=${message.messageId}',
      name: 'FirebaseMessagingService',
    );
    _payloadProcessor.logIncomingPush(message, source: 'opened');
    if (_shouldSkipDuplicatePush(message.data, source: 'opened')) {
      return;
    }
    final moderation = await _payloadProcessor.applyModerationGate(
      message.data,
      source: 'opened',
    );
    if (moderation.shouldStopRegularHandling) {
      return;
    }
    if (_shouldDropForAccessControl(message.data, source: 'opened')) {
      return;
    }
    await _serversMergeOrchestrator.applyIfPresent(
      message.data,
      source: 'opened',
    );
    if (FirebasePushPayload.fromMap(message.data).isInternalControl) {
      await _applyPushSideEffects(message.data, source: 'opened');
      developer.log(
        'push presentation suppressed reason=internal_control source=opened',
        name: 'FirebaseMessagingService',
      );
      return;
    }
    await FirebasePushCallbackRegistry.emitPushOpened(
      Map<String, dynamic>.from(message.data),
      source: 'opened',
    );
  }

  Future<void> handleInitialOpen(FirebaseMessaging messaging) async {
    final initialMessage = await messaging.getInitialMessage();
    if (initialMessage != null) {
      AppFileLogger.log(
        '[fcm] initialMessage id=${initialMessage.messageId}',
        name: 'FirebaseMessagingService',
      );
      await handleOpenedMessage(initialMessage);
    } else {
      AppFileLogger.log(
        '[fcm] initialMessage none',
        name: 'FirebaseMessagingService',
      );
      await handlePendingIosPushFallback();
    }
  }

  Future<void> handlePendingIosPushFallback() async {
    if (kIsWeb) {
      return;
    }
    if (!Platform.isIOS && !Platform.isAndroid) {
      return;
    }
    final payload = await _consumePendingIosPushPayload();
    if (payload == null) {
      AppFileLogger.log(
        '[fcm] pending ios push payload none',
        name: 'FirebaseMessagingService',
      );
      return;
    }
    AppFileLogger.log(
      '[fcm] pending ios push payload restored keys=${payload.keys.length}',
      name: 'FirebaseMessagingService',
    );
    final serversRaw = payload['servers'];
    if (serversRaw != null) {
      final encoded = serversRaw.toString();
      final shortened = encoded.length > 1500
          ? '${encoded.substring(0, 1500)}...(truncated)'
          : encoded;
      AppFileLogger.log(
        '[fcm][incoming][native-fallback] servers=$shortened',
        name: 'FirebaseMessagingService',
      );
    }
    final normalized = payload.map(
      (key, value) => MapEntry(key.toString(), value),
    );
    if (await _consumeSelfCheckIfPresent(normalized)) {
      return;
    }
    if (_shouldSkipDuplicatePush(normalized, source: 'native-fallback')) {
      return;
    }
    final moderation = await _payloadProcessor.applyModerationGate(
      normalized,
      source: 'native-fallback',
    );
    if (moderation.shouldStopRegularHandling) {
      return;
    }
    if (_shouldDropForAccessControl(normalized, source: 'native-fallback')) {
      return;
    }
    await _serversMergeOrchestrator.applyIfPresent(
      normalized,
      source: 'native-fallback',
    );
    if (FirebasePushPayload.fromMap(normalized).isInternalControl) {
      await _applyPushSideEffects(normalized, source: 'native-fallback');
      developer.log(
        'push presentation suppressed reason=internal_control source=native-fallback',
        name: 'FirebaseMessagingService',
      );
      return;
    }
    await FirebasePushCallbackRegistry.emitPushOpened(
      normalized,
      source: 'native-fallback',
    );
  }

  /// FlutterFire's iOS fallback reuses the active Runner payload/policy owner.
  /// Before it exists, the bounded wake queue retains relay recovery intent.
  static Future<void> handleIosBackgroundMessage(
    Map<String, dynamic> data, {
    DateTime? deadline,
  }) async {
    // Runner adds these fields to its local FlutterFire handoff. A value from
    // the payload can only shorten the caller's budget.
    final normalized = Map<String, dynamic>.from(data);
    final rawDeadline = normalized.remove(_runnerDeadlineKey);
    final token = normalized.remove(_runnerWakeTokenKey);
    final cap = deadline ?? DateTime.now().add(const Duration(seconds: 20));
    final nativeDeadline =
        rawDeadline is int &&
            rawDeadline >= 0 &&
            rawDeadline < cap.millisecondsSinceEpoch
        ? DateTime.fromMillisecondsSinceEpoch(rawDeadline)
        : cap;
    final handler = _iosPushPayloadHandler;
    if (handler == null) {
      await FirebasePushCallbackRegistry.emitBackgroundPush(
        normalized,
        deadline: nativeDeadline,
      );
      return;
    }
    if (token is String && token.length == 36) {
      await handler._withIosWake(
        token,
        (cancellation) => handler._handleBackgroundPayload(
          normalized,
          deadline: nativeDeadline,
          cancellation: cancellation,
        ),
      );
    } else {
      await handler._handleBackgroundPayload(
        normalized,
        deadline: nativeDeadline,
      );
    }
  }

  Future<void> _withIosWake(
    String token,
    Future<void> Function(InboundCancellation) run,
  ) async {
    final cancellation = InboundCancellation();
    _iosWakes[token] = cancellation;
    try {
      await run(cancellation);
    } finally {
      if (identical(_iosWakes[token], cancellation)) _iosWakes.remove(token);
    }
  }

  Future<void> handlePendingIosBackgroundPush({
    String? payloadJson,
    DateTime? deadline,
    InboundCancellation? cancellation,
  }) async {
    if (kIsWeb || !Platform.isIOS) {
      return;
    }
    final payload = payloadJson == null
        ? await _consumePendingIosPushPayload()
        : jsonDecode(payloadJson) as Map<String, dynamic>;
    if (payload == null) {
      return;
    }
    await _handleBackgroundPayload(
      payload,
      deadline: deadline,
      cancellation: cancellation,
    );
  }

  Future<void> _handleBackgroundPayload(
    Map<String, dynamic> normalized, {
    DateTime? deadline,
    InboundCancellation? cancellation,
  }) {
    final execution = InboundExecution(
      deadline: deadline ?? DateTime.now().add(const Duration(seconds: 20)),
      cancellation: cancellation ?? InboundCancellation(),
      diagnostic: AppFileLogger.newContext,
      isNse: false,
    );
    return execution.run(() => _applyBackgroundPayload(normalized, execution));
  }

  Future<void> _applyBackgroundPayload(
    Map<String, dynamic> normalized,
    InboundExecution execution,
  ) async {
    execution.check();
    // A duplicate wake must still await the current durable receive. A push
    // cache hit is not proof that its relay envelope was committed.
    if (await _consumeSelfCheckIfPresent(normalized)) {
      return;
    }
    execution.check();
    final moderation = await _payloadProcessor.applyModerationGate(
      normalized,
      source: 'ios-background',
    );
    if (moderation.shouldStopRegularHandling ||
        _shouldDropForAccessControl(normalized, source: 'ios-background')) {
      return;
    }
    execution.check();
    await _applyPushSideEffects(normalized, source: 'ios-background');
    await FirebasePushCallbackRegistry.emitBackgroundPush(
      normalized,
      deadline: execution.deadline,
      cancellation: execution.cancellation,
    );
  }

  Future<bool> _consumeSelfCheckIfPresent(Map<String, dynamic> data) async {
    return await _selfCheckConsumer?.call(data) ?? false;
  }

  bool _shouldSkipDuplicatePush(
    Map<String, dynamic> data, {
    required String source,
  }) {
    final key = _dedupeKeyForPush(data);
    if (key.isEmpty) {
      return false;
    }
    final now = DateTime.now();
    _recentPushPayloadKeys.removeWhere(
      (_, seenAt) => now.difference(seenAt) > _recentPushPayloadTtl,
    );
    if (_recentPushPayloadKeys.containsKey(key)) {
      AppFileLogger.log(
        '[fcm] duplicate push payload ignored source=$source key=$key',
        name: 'FirebaseMessagingService',
      );
      return true;
    }
    _recentPushPayloadKeys[key] = now;
    while (_recentPushPayloadKeys.length > _recentPushPayloadLimit) {
      _recentPushPayloadKeys.remove(_recentPushPayloadKeys.keys.first);
    }
    return false;
  }

  String _dedupeKeyForPush(Map<String, dynamic> data) {
    final payload = FirebasePushPayload.fromMap(data);
    final sequence = payload.relayMessageId.isNotEmpty
        ? payload.relayMessageId
        : (data['lastSeq']?.toString().trim() ?? '');
    final target = payload.groupId.isNotEmpty
        ? payload.groupId
        : payload.directPeerId;
    final callId = payload.callId;
    final businessId = sequence.isNotEmpty ? sequence : callId;
    if (payload.type.isEmpty || businessId.isEmpty) {
      return '';
    }
    final callPhase = payload.isCallPayload
        ? (payload.isCallEnd ? '|end' : '|invite')
        : '';
    return '${payload.type}|${payload.senderPeerId}|$target|$businessId$callPhase';
  }

  bool _shouldDropForAccessControl(
    Map<String, dynamic> data, {
    required String source,
  }) {
    final payload = FirebasePushPayload.fromMap(data);
    final peerId = payload.senderPeerId;
    if (peerId.isEmpty) {
      return false;
    }
    final decision = _accessControl.evaluateIncoming(
      peerId: peerId,
      type: payload.isCallPayload
          ? IncomingInteractionType.call
          : IncomingInteractionType.push,
    );
    if (decision == IncomingInteractionDecision.allow) {
      return false;
    }
    AppFileLogger.log(
      '[fcm] push dropped source=$source reason=${decision.name} '
      'type=${payload.type} from=$peerId',
      name: 'FirebaseMessagingService',
    );
    return true;
  }

  Future<void> showNotificationFromPush(
    RemoteMessage message, {
    bool moderationPolicyAlreadyApplied = false,
  }) async {
    _payloadProcessor.logIncomingPush(message, source: 'display');
    final moderation = moderationPolicyAlreadyApplied
        ? const FirebaseModerationProcessingResult(
            isModerationPolicy: true,
            shouldDropBecauseBanned: false,
          )
        : await _payloadProcessor.applyModerationGate(
            message.data,
            source: 'display',
          );
    if (moderation.shouldDropBecauseBanned) {
      return;
    }
    if (!moderation.isModerationPolicy &&
        _shouldDropForAccessControl(message.data, source: 'display')) {
      return;
    }
    final handledSilently = moderation.isModerationPolicy
        ? false
        : await _applyPushSideEffects(message.data, source: 'display');
    if (handledSilently) {
      return;
    }
    final notification = message.notification;
    final data = message.data;
    final payload = FirebasePushPayload.fromMap(data);
    if (payload.isInternalControl) {
      developer.log(
        'push presentation suppressed reason=internal_control source=display',
        name: 'FirebaseMessagingService',
      );
      return;
    }
    final fromPeerId = payload.senderPeerId.isNotEmpty
        ? payload.senderPeerId
        : 'unknown';

    if (payload.isCallPayload) {
      return;
    }

    final body = notification?.body ?? payload.notificationText;
    if (body.isNotEmpty) {
      await NotificationService.instance.showMessageNotification(
        fromPeerId: fromPeerId.toString(),
        message: body,
        chatId: payload.groupId.isNotEmpty ? payload.groupId : fromPeerId,
      );
    }
  }

  Future<bool> _applyPushSideEffects(
    Map<String, dynamic> data, {
    required String source,
  }) async {
    final moderation = await _payloadProcessor.applyModerationGate(
      data,
      source: source,
    );
    if (moderation.isModerationPolicy) {
      return false;
    }
    if (moderation.shouldDropBecauseBanned) {
      return true;
    }
    await _serversMergeOrchestrator.applyIfPresent(data, source: source);
    final isAccountMembershipUpdate = await _payloadProcessor
        .applyAccountMembershipUpdateFromPush(data, source: source);
    if (isAccountMembershipUpdate) {
      return true;
    }
    final isGroupMembersUpdate = await _payloadProcessor
        .applyGroupMembersUpdateFromPush(data, source: source);
    return isGroupMembersUpdate;
  }

  Future<Map<String, dynamic>?> _consumePendingIosPushPayload() async {
    try {
      final raw = await _iosPushPayloadMethodChannel.invokeMethod<String>(
        'consumeLatestPushPayload',
      );
      if (raw == null || raw.trim().isEmpty) {
        return null;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } on PlatformException catch (error, stackTrace) {
      AppFileLogger.log(
        '[fcm] pending ios push payload unavailable error=$error',
        name: 'FirebaseMessagingService',
        error: error,
        stackTrace: stackTrace,
      );
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[fcm] pending ios push payload parse failed error=$error',
        name: 'FirebaseMessagingService',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return null;
  }
}
