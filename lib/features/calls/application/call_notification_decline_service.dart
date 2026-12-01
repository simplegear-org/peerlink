// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/calls/call_control_reliable_payload.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'call_notification_decline_store.dart';

typedef CallNotificationControlSender =
    Future<void> Function({
      required String peerId,
      required String callId,
      required String text,
    });

class CallNotificationDeclineRecoveryResult {
  const CallNotificationDeclineRecoveryResult({
    required this.attempted,
    required this.completed,
    required this.failed,
  });

  final int attempted;
  final int completed;
  final int failed;
}

/// Background notification action owner; transport has no call runtime or UI.
class CallNotificationDeclineService {
  const CallNotificationDeclineService({
    required this.repository,
    required this.sendControl,
  });
  final CallNotificationDeclineStore repository;
  final CallNotificationControlSender sendControl;

  Future<bool> decline({required String peerId, required String callId}) async {
    final diagnostic = AppFileLogger.context;
    final claimed = await diagnostic.trace(
      DiagnosticEventCode.callNotificationDecline,
      DiagnosticComponent.calls,
      DiagnosticStage.admission,
      () => repository.declineIncomingPush(peerId: peerId, callId: callId),
      outcome: (claimed) =>
          claimed ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (claimed) =>
          claimed ? DiagnosticReason.none : DiagnosticReason.notFound,
    );
    if (!claimed) {
      return false;
    }
    await diagnostic.trace(
      DiagnosticEventCode.callNotificationDecline,
      DiagnosticComponent.calls,
      DiagnosticStage.dispatch,
      () => _sendReject(peerId: peerId, callId: callId),
    );
    await diagnostic.trace(
      DiagnosticEventCode.callNotificationDecline,
      DiagnosticComponent.calls,
      DiagnosticStage.persist,
      () => repository.completeNotificationDecline(
        peerId: peerId,
        callId: callId,
      ),
    );
    return true;
  }

  Future<CallNotificationDeclineRecoveryResult> recoverPending() async {
    final pending = await repository.loadPendingNotificationDeclines();
    var completed = 0;
    var failed = 0;
    for (final action in pending) {
      try {
        await _sendReject(peerId: action.peerId, callId: action.callId);
        await repository.completeNotificationDecline(
          peerId: action.peerId,
          callId: action.callId,
        );
        completed++;
      } catch (_) {
        failed++;
      }
    }
    return CallNotificationDeclineRecoveryResult(
      attempted: pending.length,
      completed: completed,
      failed: failed,
    );
  }

  Future<void> _sendReject({required String peerId, required String callId}) {
    const codec = CallControlReliablePayload();
    return sendControl(
      peerId: peerId,
      callId: callId,
      text: codec.encode(
        controlType: 'call_reject',
        callId: callId,
        data: codec.terminalData(callId: callId),
      ),
    );
  }
}
