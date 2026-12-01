// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/storage_service.dart';
import 'dart:async';
import 'package:peerlink/features/notifications/application/notification_mute_preferences.dart';
import 'package:peerlink/features/notifications/domain/notification_mute_state.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';

/// Secure-settings adapter for local notification mute preferences.
class SettingsNotificationMutePreferences
    implements NotificationMutePreferences {
  static const storageKey = 'peerlink.notification_mute.v1';

  static Future<NotificationMuteState> readBoundedState(
    ApplicationStateBox settings,
  ) async => NotificationMuteState.fromJson(
    await settings.readBoundedPath([storageKey]),
  );

  SettingsNotificationMutePreferences({
    required ApplicationStateBox settings,
    Future<void> Function()? onChanged,
    void Function(String event)? diagnosticLogger,
  }) : _onChanged = onChanged,
       _settings = settings,
       _state = NotificationMuteState.fromJson(settings.get(storageKey)),
       _diagnosticLogger = diagnosticLogger ?? _defaultDiagnosticLogger;

  final ApplicationStateBox _settings;
  final Future<void> Function()? _onChanged;
  final void Function(String event) _diagnosticLogger;
  NotificationMuteState _state;

  @override
  NotificationMuteState get state => _state;

  @override
  bool isMuted({required NotificationMuteChannel channel, required String id}) {
    return _state.isMuted(channel: channel, id: id);
  }

  @override
  Future<void> setMuted({
    required NotificationMuteChannel channel,
    required String id,
    required bool muted,
  }) async {
    final previous = _state;
    final next = _state.withMuted(channel: channel, id: id, muted: muted);
    _state = next;
    try {
      await _settings.put(storageKey, next.toJson());
    } catch (_) {
      _state = previous;
      rethrow;
    }
    final onChanged = _onChanged;
    if (onChanged != null) {
      unawaited(
        _notifyChanged(onChanged).catchError((Object _) {
          _diagnosticLogger('mute_policy_sync_unexpected_failure');
        }),
      );
    }
  }

  Future<void> _notifyChanged(Future<void> Function() onChanged) async {
    try {
      await onChanged();
    } catch (_) {
      _diagnosticLogger('mute_policy_sync_failed');
    }
  }

  static void _defaultDiagnosticLogger(String event) {
    AppFileLogger.log(
      '[notifications] best_effort_failure event=$event',
      name: 'notifications',
      diagnostic: true,
    );
  }
}
