// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'durable_badge_snapshot.dart';

import 'package:flutter/foundation.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';

import 'package:peerlink/core/notification/app_badge_service.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';
import 'package:peerlink/ui/state/calls_controller.dart';

class AppBadgeCoordinator {
  AppBadgeCoordinator({
    required AppBadgeService appBadgeService,
    required CallsController callsController,
    AndroidCallNotificationService androidCallNotifications =
        const AndroidCallNotificationService(),
    required Future<int> Function() loadDurableUnreadMessagesCount,
    this.loadDurableSnapshot,
  }) : _appBadgeService = appBadgeService,
       _callsController = callsController,
       _androidCallNotifications = androidCallNotifications,
       _loadDurableUnreadMessagesCount = loadDurableUnreadMessagesCount;

  final AppBadgeService _appBadgeService;
  final CallsController _callsController;
  final AndroidCallNotificationService _androidCallNotifications;
  final Future<int> Function() _loadDurableUnreadMessagesCount;
  final Future<DurableBadgeSnapshot> Function()? loadDurableSnapshot;
  final _unreadCount = ValueNotifier<int>(0);
  final _missedCount = ValueNotifier<int>(0);
  ValueListenable<int> get unreadMessagesCountListenable => _unreadCount;
  ValueListenable<int> get missedCallsCountListenable => _missedCount;
  bool _foreground = false;
  bool _disposed = false;
  int? _syncedUnread;
  int? _syncedMissed;
  Future<void>? _refreshInFlight;
  bool _refreshRequested = false;

  /// Reconciles durable counters on foreground entry only.
  ///
  /// Runtime mutations wake this coordinator explicitly; background/headless
  /// mutations are reconciled on the next resume or completed push catch-up.
  void setForeground(bool foreground) {
    if (_disposed || _foreground == foreground) return;
    _foreground = foreground;
    if (foreground) {
      syncAppIconBadge();
    }
  }

  Future<void> refreshDurableCounts() {
    if (_disposed) return Future<void>.value();
    _refreshRequested = true;
    return _refreshInFlight ??= _drainRefreshes().whenComplete(() {
      _refreshInFlight = null;
    });
  }

  Future<void> _drainRefreshes() async {
    while (_refreshRequested && !_disposed) {
      _refreshRequested = false;
      await _refreshCounts();
    }
  }

  Future<void> _refreshCounts() async {
    final snapshot = await loadDurableSnapshot?.call();
    final unread = snapshot?.unread ?? await _loadDurableUnreadMessagesCount();
    final missed =
        snapshot?.missed ?? await _callsController.loadMissedCallsBadgeCount();
    if (_disposed || _refreshRequested) return;
    _unreadCount.value = unread;
    _missedCount.value = missed;
    _missedCallsCount = missed;
    // Initial restoration also repairs an OS badge left by the prior process.
    if (_syncedUnread != unread || _syncedMissed != missed) {
      await _appBadgeService.syncFromUi(
        unreadMessages: unread,
        missedCalls: missed,
      );
      _syncedUnread = unread;
      _syncedMissed = missed;
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _foreground = false;
    await _missedCallsRefreshTail;
    try {
      await _refreshInFlight;
    } catch (error) {
      AppFileLogger.log(
        'Badge refresh failed during disposal (${error.runtimeType})',
      );
    }
    _unreadCount.dispose();
    _missedCount.dispose();
  }

  int _missedCallsCount = 0;
  Future<void> _missedCallsRefreshTail = Future<void>.value();

  int get missedCallsCount => _missedCallsCount;

  Future<void> refreshMissedCallsBadge({required bool markSeen}) {
    if (_disposed) return Future<void>.value();
    final previous = _missedCallsRefreshTail;
    final next = () async {
      await previous;
      if (markSeen) {
        await _callsController.markMissedCallsSeenNow();
        await _androidCallNotifications.cancelAllCallNotifications();
      }
      // Drain an older snapshot before publishing mark-seen persistence.
      await _refreshInFlight;
      await refreshDurableCounts();
    }();
    _missedCallsRefreshTail = next.then<void>((_) {}, onError: (_, _) {});
    return next;
  }

  void syncAppIconBadge() {
    // UI callbacks are wake-ups; their in-memory counts are not authoritative.
    unawaited(
      refreshDurableCounts().catchError((Object error) {
        AppFileLogger.log(
          'Durable badge refresh failed (${error.runtimeType})',
        );
      }),
    );
  }
}
