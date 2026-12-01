// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/app/background/headless_message_runtime_owner.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

typedef BackgroundFetchFinish = void Function(String taskId);

/// Runs Android background_fetch through the same minimal headless graph as
/// FCM delivery. It deliberately has no foreground node or UI dependency.
Future<void> runAndroidBackgroundFetchHeadlessTask({
  required String taskId,
  required bool timeout,
  required BackgroundFetchFinish finish,
  HeadlessMessageRuntimeOwner? owner,
}) async {
  StartupDiagnostics.mark(
    'fcm_background_engine:start',
    engineRole: 'background_fetch_headless',
  );
  final runtimeOwner = owner ?? backgroundHeadlessMessageRuntimeOwner;
  AppFileLogger.log(
    '[background_fetch] task=$taskId timeout=$timeout',
    name: 'background_fetch',
  );
  if (timeout) {
    runtimeOwner.expireFetchTask(taskId);
    try {
      await runtimeOwner.disposeIfIdle();
    } finally {
      finish(taskId);
    }
    return;
  }
  final cancellation = runtimeOwner.beginFetchTask(taskId);
  if (cancellation == null) return;
  final execution = InboundExecution(
    deadline: DateTime.now().add(const Duration(seconds: 20)),
    cancellation: cancellation,
    diagnostic: AppFileLogger.newContext.forProcess(
      DiagnosticProcessRole.androidWorker,
    ),
    isNse: false,
  );
  try {
    await execution.run(
      () => runtimeOwner.use(
        (runtime) => runtime.backgroundMessageSync.requestSync(
          trigger: BackgroundMessageSyncTrigger.manualRetry,
          deadline: execution.deadline,
          cancellation: cancellation,
        ),
      ),
    );
  } catch (error, stackTrace) {
    AppFileLogger.log(
      '[background_fetch] catch-up failed',
      name: 'background_fetch',
      error: error,
      stackTrace: stackTrace,
    );
  } finally {
    if (runtimeOwner.finishFetchTask(taskId, cancellation)) finish(taskId);
  }
}
