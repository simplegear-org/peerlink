// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:peerlink/core/firebase/firebase_messaging_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/calls/platform/ios_callkit_service.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';

typedef AppRestrictionStatusRefresh =
    Future<void> Function({required String reason});
typedef ModerationLifecycleResume = void Function();
typedef PendingInviteResume = Future<void> Function();
typedef PendingCallDeclineResume = Future<void> Function();

class AppLifecycleCoordinator {
  AppLifecycleCoordinator({
    this.chatStorageActivity,
    required AppRestrictionStatusRefresh refreshRestrictionStatus,
    ModerationLifecycleResume? retryModerationReports,
    PendingInviteResume? retryPendingInvite,
    PendingCallDeclineResume? retryPendingCallDeclines,
    BackgroundMessageSyncCoordinator? messageSync,
    IosCallkitService? iosCallkitService,
  }) : _refreshRestrictionStatus = refreshRestrictionStatus,
       _retryModerationReports = retryModerationReports,
       _retryPendingInvite = retryPendingInvite,
       _retryPendingCallDeclines = retryPendingCallDeclines,
       _messageSync = messageSync,
       _iosCallkitService = iosCallkitService ?? IosCallkitService.instance;

  final AppRestrictionStatusRefresh _refreshRestrictionStatus;
  final ({int operations, bool open}) Function()? chatStorageActivity;
  final ModerationLifecycleResume? _retryModerationReports;
  final PendingInviteResume? _retryPendingInvite;
  final PendingCallDeclineResume? _retryPendingCallDeclines;
  final BackgroundMessageSyncCoordinator? _messageSync;
  final IosCallkitService _iosCallkitService;
  bool _suspensionAudited = false;

  void handleLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      unawaited(_iosCallkitService.syncIncomingPresentationForBackground());
    }
    if (Platform.isIOS &&
        !_suspensionAudited &&
        (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused)) {
      _suspensionAudited = true;
      final active = ApplicationPersistence.activeWriterLeaseCount;
      final log = AppFileLogger.instance.diagnostics;
      log.event(
        log.context(),
        DiagnosticEventCode.storageSuspendAudit,
        DiagnosticComponent.storage,
        DiagnosticStage.operation,
        active == 0 ? DiagnosticResult.success : DiagnosticResult.deferred,
        reason: active == 0
            ? DiagnosticReason.none
            : DiagnosticReason.writerLeaseInFlight,
        count: active,
        elapsed: ApplicationPersistence.oldestWriterLeaseAge,
      );
      final stateConnections = CanonicalApplicationState.activeConnectionCount;
      final activity = chatStorageActivity?.call();
      final chatOperations = activity?.operations ?? 0;
      final chatOpen = activity?.open ?? false;
      log.event(
        log.context(),
        DiagnosticEventCode.storageStateSuspendAudit,
        DiagnosticComponent.storage,
        DiagnosticStage.operation,
        stateConnections == 0
            ? DiagnosticResult.success
            : DiagnosticResult.deferred,
        reason: stateConnections == 0
            ? DiagnosticReason.none
            : DiagnosticReason.writerLeaseInFlight,
        count: stateConnections,
      );
      log.event(
        log.context(),
        DiagnosticEventCode.storageChatSuspendAudit,
        DiagnosticComponent.storage,
        DiagnosticStage.operation,
        chatOpen || chatOperations != 0
            ? DiagnosticResult.deferred
            : DiagnosticResult.success,
        reason: chatOpen || chatOperations != 0
            ? DiagnosticReason.writerLeaseInFlight
            : DiagnosticReason.none,
        count: chatOperations,
      );
    }
    if (state != AppLifecycleState.resumed) return;
    _suspensionAudited = false;
    unawaited(_iosCallkitService.refreshVoipRegistration(reason: 'resume'));
    unawaited(_refreshRestrictionStatus(reason: 'resume'));
    _retryModerationReports?.call();
    if (_retryPendingInvite != null) {
      unawaited(_retryPendingInvite());
    }
    if (_retryPendingCallDeclines != null) {
      unawaited(_retryPendingCallDeclines());
    }
    final messageSync = _messageSync;
    if (messageSync != null) {
      unawaited(
        messageSync
            .requestSync(trigger: BackgroundMessageSyncTrigger.appResume)
            .catchError((Object error, StackTrace stackTrace) {
              AppFileLogger.log(
                '[background_sync] resume catch-up failed',
                error: error,
                stackTrace: stackTrace,
              );
            }),
      );
    }
    unawaited(FirebaseMessagingService.consumePendingOpenedPushIfAny());
  }
}
