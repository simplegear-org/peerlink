// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import '../messaging/inbound_execution.dart';
import '../runtime/account_membership_update_payload.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/moderation_policy_service.dart';
import '../runtime/server_update_callback_registry.dart';
import '../runtime/structured_diagnostic.dart';
import 'firebase_push_models.dart';

class FirebasePushCallbackRegistry {
  static Future<void> Function(PushServerUpdate update)?
  get onServersFromPush => ServerUpdateCallbackRegistry.onServersUpdate;
  static set onServersFromPush(
    Future<void> Function(PushServerUpdate update)? callback,
  ) => ServerUpdateCallbackRegistry.onServersUpdate = callback;

  static Future<void> Function(AccountMembershipUpdatePayload payload)?
  onAccountMembershipUpdateFromPush;
  static Future<void> Function(
    Map<String, dynamic> payload, {
    String? sourcePeerId,
  })?
  onGroupMembersUpdateFromPush;
  static Future<void> Function(
    ModerationPolicySnapshot snapshot, {
    required String source,
  })?
  onModerationPolicyFromPush;
  static Future<void> Function(
    Map<String, dynamic> data, {
    required String source,
  })?
  onPushOpened;
  static Future<void> Function(Map<String, dynamic> data)? onBackgroundPush;

  static ({Map<String, dynamic> data, String source})? _pendingOpenedPushData;
  static const int _pendingBackgroundPushLimit = 16;
  static const Duration _pendingBackgroundPushWait = Duration(seconds: 15);
  static const _backgroundDeadlineKey = #peerlinkBackgroundPushDeadline;
  static DateTime? get backgroundDeadline =>
      (Zone.current[_backgroundDeadlineKey] as InboundExecution?)?.deadline;
  static InboundCancellation? get backgroundCancellation =>
      (Zone.current[_backgroundDeadlineKey] as InboundExecution?)?.cancellation;
  static final List<_PendingBackgroundPush> _pendingBackgroundPushData =
      <_PendingBackgroundPush>[];

  static Future<void> consumePendingOpenedPushIfAny() async {
    final pending = _pendingOpenedPushData;
    if (pending == null) {
      return;
    }
    final callback = onPushOpened;
    if (callback == null) {
      return;
    }
    _pendingOpenedPushData = null;
    try {
      await callback(
        Map<String, dynamic>.from(pending.data),
        source: pending.source,
      );
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[fcm] consume pending opened push failed error=$error',
        name: 'FirebaseMessagingService',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  static Future<void> emitPushOpened(
    Map<String, dynamic> data, {
    required String source,
  }) async {
    final callback = onPushOpened;
    if (callback == null) {
      _pendingOpenedPushData = (
        data: Map<String, dynamic>.from(data),
        source: source,
      );
      return;
    }
    try {
      await callback(Map<String, dynamic>.from(data), source: source);
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[fcm] onPushOpened callback failed error=$error '
        'source=$source',
        name: 'FirebaseMessagingService',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  static Future<void> consumePendingBackgroundPushIfAny() async {
    final callback = onBackgroundPush;
    if (callback == null || _pendingBackgroundPushData.isEmpty) {
      return;
    }
    final pending = List<_PendingBackgroundPush>.from(
      _pendingBackgroundPushData,
    );
    _pendingBackgroundPushData.clear();
    // Submit together so early bursts share the existing single-flight owner.
    await Future.wait(
      pending.map((item) async {
        item.endAdmissionWait();
        try {
          await _invokeBackground(callback, item.data, item.execution);
          if (!item.completer.isCompleted) {
            item.completer.complete();
          }
        } catch (error, stackTrace) {
          if (!item.completer.isCompleted) {
            item.completer.completeError(error, stackTrace);
          }
          item.execution.diagnostic.event(
            DiagnosticEventCode.backgroundSync,
            DiagnosticComponent.push,
            DiagnosticStage.completion,
            DiagnosticResult.deferred,
            reason: classifyDiagnosticError(error),
          );
        }
      }),
    );
  }

  static Future<void> _invokeBackground(
    Future<void> Function(Map<String, dynamic>) callback,
    Map<String, dynamic> data,
    InboundExecution execution,
  ) {
    return Future.sync(() {
      execution.check();
      return execution.run(
        () => runZoned(
          () => callback(Map<String, dynamic>.from(data)),
          zoneValues: {_backgroundDeadlineKey: execution},
        ),
      );
    });
  }

  static Future<void> emitBackgroundPush(
    Map<String, dynamic> data, {
    DateTime? deadline,
    InboundCancellation? cancellation,
  }) async {
    final until = deadline ?? DateTime.now().add(const Duration(seconds: 20));
    final execution = InboundExecution(
      deadline: until,
      cancellation: cancellation ?? InboundCancellation(),
      isNse: false,
    );
    execution.check();
    final callback = onBackgroundPush;
    if (callback == null) {
      final pending = _PendingBackgroundPush(
        data: Map<String, dynamic>.from(data),
        execution: execution,
      );
      _pendingBackgroundPushData.add(pending);
      while (_pendingBackgroundPushData.length > _pendingBackgroundPushLimit) {
        final dropped = _pendingBackgroundPushData.removeAt(0);
        dropped.endAdmissionWait();
        if (!dropped.completer.isCompleted) {
          dropped.completer.completeError(
            const InboundStopped(
              InboundRunStatus.retryRequired,
              reason: DiagnosticReason.boundedStateLimitExceeded,
            ),
          );
        }
      }
      AppFileLogger.log(
        '[fcm] background push queued pending=${_pendingBackgroundPushData.length}',
        name: 'FirebaseMessagingService',
      );
      pending.detach = execution.cancellation.listen(() {
        _pendingBackgroundPushData.remove(pending);
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(
            InboundStopped(
              InboundRunStatus.cancelled,
              reason: execution.cancellation.reason,
            ),
          );
        }
      });
      final limit = execution.remaining < _pendingBackgroundPushWait
          ? execution.remaining
          : _pendingBackgroundPushWait;
      pending.admissionTimer = Timer(limit, () {
        execution.cancellation.cancel(
          DiagnosticReason.backgroundExecutionDeadline,
        );
      });
      try {
        await pending.completer.future;
      } finally {
        pending.endAdmissionWait();
      }
      return;
    }
    try {
      await _invokeBackground(callback, data, execution);
    } catch (error) {
      execution.diagnostic.event(
        DiagnosticEventCode.backgroundSync,
        DiagnosticComponent.push,
        DiagnosticStage.completion,
        DiagnosticResult.deferred,
        reason: classifyDiagnosticError(error),
      );
      rethrow;
    }
  }

  static void trackPendingServersApply(Future<void> future) {
    ServerUpdateCallbackRegistry.trackPendingServersApply(future);
  }

  static Future<void> waitForPendingServersApply({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    await ServerUpdateCallbackRegistry.waitForPendingServersApply(
      timeout: timeout,
      logName: 'FirebaseMessagingService',
      logPrefix: '[fcm]',
    );
  }
}

class _PendingBackgroundPush {
  _PendingBackgroundPush({required this.data, required this.execution});

  final Map<String, dynamic> data;
  final InboundExecution execution;
  final Completer<void> completer = Completer<void>();
  Timer? admissionTimer;
  void Function()? detach;

  void endAdmissionWait() {
    admissionTimer?.cancel();
    detach?.call();
    admissionTimer = null;
    detach = null;
  }
}
