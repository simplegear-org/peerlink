// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import '../firebase/firebase_push_payload.dart';
import '../runtime/storage_service.dart';
import '../runtime/chat_database.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import 'notification_service.dart';

class AppBadgeService {
  AppBadgeService({
    required StorageService storage,
    Future<int> Function()? loadUnreadMessagesCount,
    Future<int> Function()? loadDurableTotal,
  }) : _storage = storage,
       _loadUnreadMessagesCountOverride = loadUnreadMessagesCount,
       _loadDurableTotal = loadDurableTotal;

  static const String _handledPushEventsKey =
      'peerlink.app.badge_handled_push_events';
  static const int _handledPushEventsLimit = 100;

  final StorageService _storage;
  final Future<int> Function()? _loadUnreadMessagesCountOverride;
  final Future<int> Function()? _loadDurableTotal;

  int totalForUi({required int unreadMessages, required int missedCalls}) {
    return unreadMessages + missedCalls;
  }

  Future<int> syncFromUi({
    required int unreadMessages,
    required int missedCalls,
  }) async {
    final total = totalForUi(
      unreadMessages: unreadMessages,
      missedCalls: missedCalls,
    );
    await NotificationService.instance.syncStoredBadgeCount(total);
    return total;
  }

  Future<int> syncFromStorage() async {
    await _storage.initLightweight();
    final total = await _loadTotalFromStorage();
    await NotificationService.instance.syncStoredBadgeCount(total);
    return total;
  }

  /// An optional icon refresh cannot block iOS startup. Snapshot failures are
  /// already classified by the durable reader and leave the prior badge intact.
  Future<void> syncOnStartup({required bool optional}) async {
    try {
      await AppFileLogger.context.trace(
        DiagnosticEventCode.notificationPresentation,
        DiagnosticComponent.runtime,
        DiagnosticStage.notification,
        syncFromStorage,
        checkpoint: DiagnosticCheckpoint.badgeStartup,
      );
    } catch (_) {
      if (!optional) rethrow;
    }
  }

  Future<int> applyBackgroundPushHint(Map<String, dynamic> data) async {
    final payload = FirebasePushPayload.fromMap(data);
    if (!payload.isMessageLike || payload.isInternalControl) {
      return NotificationService.instance.readStoredBadgeCount();
    }
    await _storage.init();
    final eventKey = _backgroundEventKey(payload);
    if (eventKey.isEmpty) {
      return NotificationService.instance.readStoredBadgeCount();
    }
    final settings = _storage.getSettings();
    final handled = _readHandledPushEvents(settings.get(_handledPushEventsKey));
    if (handled.contains(eventKey)) {
      return NotificationService.instance.readStoredBadgeCount();
    }
    handled.add(eventKey);
    while (handled.length > _handledPushEventsLimit) {
      handled.removeAt(0);
    }
    await settings.put(_handledPushEventsKey, handled);
    return NotificationService.instance.incrementStoredBadgeCount();
  }

  Future<int> _loadTotalFromStorage() async {
    if (_loadDurableTotal != null) return _loadDurableTotal();
    final unreadMessages = await _loadUnreadMessagesCount();
    final missedCalls = await _loadMissedCallsCount();
    return unreadMessages + missedCalls;
  }

  Future<int> _loadUnreadMessagesCount() async {
    final override = _loadUnreadMessagesCountOverride;
    if (override != null) {
      return override();
    }
    return ChatDatabaseService.runWithRecovery(
      (database) => database.unreadMessagesCount(),
      operation: 'unreadMessagesCount',
    );
  }

  Future<int> _loadMissedCallsCount() =>
      CallLogRepository(storage: _storage).loadMissedCallsBadgeCount();

  String _backgroundEventKey(FirebasePushPayload payload) {
    final type = payload.type.trim();
    final sender = payload.senderPeerId.trim();
    final target = payload.groupId.trim().isNotEmpty
        ? payload.groupId.trim()
        : payload.directPeerId.trim();
    final seq = payload.relayMessageId.trim();
    if (type.isEmpty || sender.isEmpty || seq.isEmpty) {
      return '';
    }
    return '$type|$sender|$target|$seq';
  }

  List<String> _readHandledPushEvents(Object? raw) {
    if (raw is! List) {
      return <String>[];
    }
    return raw
        .map((item) => item.toString().trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: true);
  }
}
