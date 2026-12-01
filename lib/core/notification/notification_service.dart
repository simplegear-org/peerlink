// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_badger/flutter_app_badger.dart';

import '../runtime/storage_service.dart';
import '../../features/profile/application/peer_display_name_service.dart';
import '../../features/profile/infrastructure/stored_peer_display_names.dart';

class NotificationService {
  NotificationService._();

  static final NotificationService instance = NotificationService._();
  static const String _badgeCountStorageKey = 'peerlink.app.badge_count';
  static const MethodChannel _androidMessageNotifications = MethodChannel(
    'peerlink/android_message_notifications/methods',
  );
  static const MethodChannel _androidCallerNames = MethodChannel(
    'peerlink/android_caller_names/methods',
  );

  bool _initialized = false;
  bool _permissionGranted = false;
  int _badgeCount = 0;
  bool? _isBadgeSupported;
  StorageService? _storage;
  PeerDisplayNameService? _displayNames;
  bool _suppressForegroundNotifications = true;

  void configureStorage(StorageService storage) {
    _storage = storage;
    _displayNames = null;
  }

  void setHeadlessMessageDelivery(bool enabled) {
    _suppressForegroundNotifications = !enabled;
  }

  Future<bool> init() async {
    if (_initialized) return _permissionGranted;
    _initialized = true;
    // Android checks POST_NOTIFICATIONS again at the native boundary. The
    // permission prompt itself is owned by Firebase Messaging.
    _permissionGranted = true;
    return _permissionGranted;
  }

  Future<void> _updateAppBadge() async {
    try {
      final supported = _isBadgeSupported ??=
          await FlutterAppBadger.isAppBadgeSupported();
      if (!supported) {
        return;
      }
      if (_badgeCount > 0) {
        await FlutterAppBadger.updateBadgeCount(_badgeCount);
      } else {
        await FlutterAppBadger.removeBadge();
      }
    } catch (_) {
      // Diagnostics disabled.
    }
  }

  void setBadgeCount(int count) {
    _badgeCount = count < 0 ? 0 : count;
    unawaited(_syncBadgeState());
  }

  void incrementBadgeCount() {
    _badgeCount += 1;
    unawaited(_syncBadgeState());
  }

  void clearBadgeCount() {
    _badgeCount = 0;
    unawaited(_syncBadgeState());
  }

  Future<void> dismissMessageNotifications(String chatId) async {
    if (chatId.trim().isEmpty) {
      return;
    }
    try {
      await _androidMessageNotifications.invokeMethod<void>(
        'cancelAllMessageNotifications',
        chatId,
      );
    } on MissingPluginException {
      // The native bridge exists only on Android.
    }
  }

  Future<void> syncAndroidCallerNames(Map<String, String> names) async {
    try {
      await _androidCallerNames.invokeMethod<void>('syncCallerNames', names);
    } on MissingPluginException {
      // The native bridge exists only on Android.
    }
  }

  Future<void> syncStoredBadgeCount(int count) async {
    _badgeCount = count < 0 ? 0 : count;
    await _syncBadgeState();
  }

  Future<int> incrementStoredBadgeCount({int delta = 1}) async {
    final current = await readStoredBadgeCount();
    final next = current + delta;
    await syncStoredBadgeCount(next);
    return _badgeCount;
  }

  Future<int> readStoredBadgeCount() async {
    try {
      final storage = _storage;
      if (storage == null) {
        return _badgeCount < 0 ? 0 : _badgeCount;
      }
      await storage.init();
      final raw = storage.getSettings().get(_badgeCountStorageKey);
      if (raw is int) {
        return raw < 0 ? 0 : raw;
      }
      if (raw is num) {
        final value = raw.toInt();
        return value < 0 ? 0 : value;
      }
      final parsed = int.tryParse(raw?.toString() ?? '');
      if (parsed == null || parsed < 0) {
        return 0;
      }
      return parsed;
    } catch (_) {
      return _badgeCount < 0 ? 0 : _badgeCount;
    }
  }

  Future<void> _syncBadgeState() async {
    await _persistBadgeCount();
    await _updateAppBadge();
  }

  Future<void> _persistBadgeCount() async {
    try {
      final storage = _storage;
      if (storage == null) {
        return;
      }
      await storage.initLightweight();
      await storage.getSettings().put(_badgeCountStorageKey, _badgeCount);
    } catch (_) {
      // Diagnostics disabled.
    }
  }

  Future<void> showMessageNotification({
    required String fromPeerId,
    required String message,
    String? chatId,
    String? messageId,
    String? senderPeerId,
    String? groupTitle,
    int? badgeCount,
    bool suppressIfForeground = true,
  }) async {
    if (badgeCount != null) {
      _badgeCount = badgeCount < 0 ? 0 : badgeCount;
      await _syncBadgeState();
    }
    if (!Platform.isAndroid || message.trim().isEmpty) {
      return;
    }
    try {
      if ((suppressIfForeground && _suppressForegroundNotifications) &&
          _shouldSuppressForegroundNotification()) {
        return;
      }
      if (!_initialized) {
        await init();
      }

      if (!_initialized || !_permissionGranted) {
        return;
      }
      // Only the authenticated Chat inbound owner supplies groupTitle/senderPeerId.
      // The canonical chatId owns dismissal; display labels are never keys.
      final group = groupTitle != null && groupTitle.trim().isNotEmpty;
      final title = group ? groupTitle.trim() : _senderLabel(fromPeerId);
      final sender = senderPeerId?.trim() ?? '';
      final body = group && sender.isNotEmpty
          ? '${_senderLabel(sender)}: ${message.trim()}'
          : message.trim();
      await _androidMessageNotifications
          .invokeMethod<void>('showMessageNotification', <String, String>{
            'chatId': (chatId ?? fromPeerId).trim(),
            'messageId': (messageId ?? '').trim(),
            'title': title,
            'body': body,
          });
    } on MissingPluginException {
      // The native bridge exists only on Android.
    }
  }

  String _senderLabel(String peerId) {
    final normalized = peerId.trim();
    final storage = _storage;
    if (normalized.isEmpty || storage == null) return normalized;
    return (_displayNames ??= StoredPeerDisplayNames.create(
      storage,
    )).displayNameFor(normalized, compact: false);
  }

  Future<void> showIncomingCallNotification({
    required String fromPeerId,
    required bool isVideo,
  }) async {
    try {
      if (_shouldSuppressForegroundNotification()) {
        return;
      }
      if (!_initialized) {
        await init();
      }
      if (!_initialized || !_permissionGranted) {
        return;
      }
    } catch (_) {
      // Diagnostics disabled.
    }
  }

  bool _shouldSuppressForegroundNotification() {
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    return lifecycleState == AppLifecycleState.resumed;
  }
}
