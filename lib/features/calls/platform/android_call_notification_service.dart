// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:peerlink/core/calls/call_invite_freshness_policy.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

class AndroidCallNotificationService {
  const AndroidCallNotificationService();

  static const MethodChannel _channel = MethodChannel(
    'peerlink/android_call_notifications/methods',
  );
  static const MethodChannel _windowChannel = MethodChannel(
    'peerlink/android_call_window/methods',
  );

  Stream<(String, String)> get declines {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const Stream.empty();
    }
    return const EventChannel(
      'peerlink/android_call_notifications/declines',
    ).receiveBroadcastStream().map((value) {
      final action = Map<String, dynamic>.from(value as Map);
      return (action['peerId'] as String, action['callId'] as String);
    });
  }

  Future<void> showIncomingCall({
    required String peerId,
    required String callId,
    required bool isVideo,
    required String callerName,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final remaining = const CallInviteFreshnessPolicy(
      maxAge: CallInviteFreshnessPolicy.ringingWindow,
    ).remaining(callId);
    await AppFileLogger.context.trace(
      DiagnosticEventCode.callNotificationPresentation,
      DiagnosticComponent.calls,
      DiagnosticStage.notification,
      () => _channel.invokeMethod<String>('showIncomingCall', {
        'peerId': peerId,
        'callId': callId,
        'mediaType': isVideo ? 'video' : 'audio',
        'callerName': callerName,
        'ringingTimeoutMs': remaining.inMilliseconds,
      }),
      outcome: (status) => switch (status) {
        'posted' => DiagnosticResult.success,
        'foreground' ||
        'already_posted' ||
        'heads_up_only' ||
        'permission_denied' ||
        'blocked' ||
        'inactive' => DiagnosticResult.deferred,
        _ => DiagnosticResult.failed,
      },
      reason: (status) => switch (status) {
        'posted' || 'foreground' || 'already_posted' => DiagnosticReason.none,
        'heads_up_only' ||
        'permission_denied' => DiagnosticReason.permissionDenied,
        'blocked' => DiagnosticReason.blockedCaller,
        'inactive' => DiagnosticReason.notFound,
        'invalid_configuration' => DiagnosticReason.invalidConfiguration,
        _ => DiagnosticReason.nativeReplyInvalid,
      },
    );
  }

  Future<void> cancelIncomingCall(String callId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('cancelIncomingCall', callId);
  }

  Future<void> connectIncomingCall(String callId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('connectIncomingCall', callId);
  }

  Future<bool> updateCallWindow(String callId, {required bool visible}) async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    return await AppFileLogger.newContext.trace(
          DiagnosticEventCode.callNotificationPresentation,
          DiagnosticComponent.calls,
          DiagnosticStage.notification,
          () => _windowChannel.invokeMethod<bool>(
            visible ? 'present' : 'close',
            callId,
          ),
          checkpoint: visible
              ? DiagnosticCheckpoint.androidCallWindowPresent
              : DiagnosticCheckpoint.androidCallWindowClose,
          outcome: (changed) => changed == true
              ? DiagnosticResult.success
              : DiagnosticResult.deferred,
          reason: (changed) => changed == true
              ? DiagnosticReason.none
              : DiagnosticReason.notFound,
        ) ==
        true;
  }

  Future<bool> acquireForegroundMessagingRuntimeLease() async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    return await _channel.invokeMethod<bool>(
          'acquireForegroundMessagingRuntimeLease',
        ) ??
        false;
  }

  Future<void> releaseForegroundMessagingRuntimeLease() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('releaseForegroundMessagingRuntimeLease');
  }

  Future<void> acknowledgeDecline(String callId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('ackNotificationDecline', callId);
  }

  Future<void> releaseDecline(String callId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('releaseNotificationDecline', callId);
  }

  Future<void> cancelAllCallNotifications() async {
    try {
      await _channel.invokeMethod<void>('cancelAllCallNotifications');
    } on MissingPluginException {
      // Non-Android platforms do not expose this bridge.
    }
  }
}
