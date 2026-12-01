// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/app/background/headless_message_runtime_owner.dart';
import 'package:peerlink/core/firebase/firebase_push_inbound_service.dart';
import 'package:peerlink/core/firebase/firebase_push_presentation_handler.dart';
import 'package:peerlink/core/firebase/firebase_push_payload.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/notification/app_badge_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

/// Cross-platform FCM background entry point. It owns an isolate-local
/// dependency graph and never reads the foreground runtime singleton.
@pragma('vm:entry-point')
Future<void> firebaseBackgroundMessageHandler(RemoteMessage message) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  StartupDiagnostics.mark(
    'fcm_background_engine:start',
    engineRole: 'background_fcm',
  );
  if (Platform.isIOS) {
    // FlutterFire runs in Runner's isolate on iOS; await its existing owner.
    // An early wake waits in the bounded registry, never creates another graph.
    await FirebasePushPresentationHandler.handleIosBackgroundMessage(
      message.data,
      deadline: deadline,
    );
    return;
  }
  final execution = InboundExecution(
    deadline: deadline,
    cancellation: InboundCancellation(),
    diagnostic: AppFileLogger.newContext.forProcess(
      DiagnosticProcessRole.androidWorker,
    ),
    isNse: false,
  );
  await execution.run(
    () => _handleAndroidBackgroundMessage(message, execution),
  );
}

Future<void> _handleAndroidBackgroundMessage(
  RemoteMessage message,
  InboundExecution execution,
) async {
  final payload = FirebasePushPayload.fromMap(message.data);
  if (Platform.isAndroid && payload.isCallPayload) {
    await backgroundHeadlessMessageRuntimeOwner.useStorage((storage) async {
      if (Firebase.apps.isEmpty) await Firebase.initializeApp();
      execution.check();
      await FirebasePushInboundService(
        storage: storage,
      ).handleBackgroundMessage(
        message,
        presentNotification: false,
        applyBadgeHint: false,
      );
    });
    return;
  }

  await backgroundHeadlessMessageRuntimeOwner.use((runtime) async {
    if (Firebase.apps.isEmpty) await Firebase.initializeApp();
    execution.check();
    final storage = runtime.storage;
    final inbound = FirebasePushInboundService(storage: storage);
    await inbound.handleBackgroundMessage(
      message,
      presentNotification: false,
      applyBadgeHint: false,
    );

    final shouldPresentMessage = payload.isMessageWakeup;
    try {
      await runtime.backgroundMessageSync.requestSync(
        trigger: BackgroundMessageSyncTrigger.pushWakeup,
        relayServers: payload.relayServers,
        retryForRelayVisibility:
            payload.isMessageWakeup || payload.isControlWakeup,
        deadline: execution.deadline,
        cancellation: execution.cancellation,
      );
      if (shouldPresentMessage) {
        execution.check();
        await AppBadgeService(storage: storage).syncFromStorage();
      }
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[background_fcm] catch-up failed type=${payload.type}',
        name: 'background_fcm',
        error: error,
        stackTrace: stackTrace,
      );
    }
  });
}

/// Compatibility entry point for Android builds registered before the generic
/// handler was introduced.
@pragma('vm:entry-point')
Future<void> androidFcmBackgroundMessageHandler(RemoteMessage message) {
  return firebaseBackgroundMessageHandler(message);
}
