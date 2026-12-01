// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/services.dart';
import 'package:peerlink/app/background/headless_message_runtime_owner.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/app/composition/headless_call_notification_action_composition.dart';

Future<void> runAndroidCallNotificationActionJob() {
  final diagnostic = AppFileLogger.newContext.forProcess(
    DiagnosticProcessRole.androidWorker,
  );
  return diagnostic.run(() => _runJob(diagnostic));
}

Future<void> _runJob(DiagnosticContext diagnostic) async {
  const channel = MethodChannel('peerlink/android_call_decline_job');
  var retry = false;
  try {
    await diagnostic.trace(
      DiagnosticEventCode.callNotificationDecline,
      DiagnosticComponent.calls,
      DiagnosticStage.operation,
      () async {
        final actions =
            await channel.invokeListMethod<dynamic>('pending') ?? const [];
        await backgroundHeadlessMessageRuntimeOwner.useStorage((storage) async {
          final composition = HeadlessCallNotificationActionComposition(
            storage: storage,
          );
          try {
            for (final raw in actions) {
              final action = Map<String, dynamic>.from(raw as Map);
              try {
                await diagnostic.child().trace(
                  DiagnosticEventCode.callNotificationDecline,
                  DiagnosticComponent.calls,
                  DiagnosticStage.operation,
                  () async {
                    final callId = action['callId'] as String;
                    await composition.service.decline(
                      peerId: action['peerId'] as String,
                      callId: callId,
                    );
                    await AppFileLogger.context.trace(
                      DiagnosticEventCode.callNotificationDecline,
                      DiagnosticComponent.calls,
                      DiagnosticStage.ack,
                      () => channel.invokeMethod<void>('ack', callId),
                    );
                  },
                  attempt: action['attempt'] as int?,
                );
              } catch (_) {
                retry = true;
              }
            }
          } finally {
            await composition.dispose();
          }
        });
      },
      outcome: (_) =>
          retry ? DiagnosticResult.deferred : DiagnosticResult.success,
      reason: (_) =>
          retry ? DiagnosticReason.retryRequired : DiagnosticReason.none,
    );
  } catch (_) {
    retry = true;
  } finally {
    try {
      await diagnostic.trace(
        DiagnosticEventCode.callNotificationDecline,
        DiagnosticComponent.calls,
        DiagnosticStage.cleanup,
        backgroundHeadlessMessageRuntimeOwner.disposeIfIdle,
      );
    } catch (_) {
      retry = true;
    } finally {
      await diagnostic.trace(
        DiagnosticEventCode.callNotificationDecline,
        DiagnosticComponent.calls,
        DiagnosticStage.completion,
        () => channel.invokeMethod<void>('finish', retry),
      );
    }
  }
}
