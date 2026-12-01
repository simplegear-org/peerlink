// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/core/runtime/storage_service.dart';
import '../application/notification_preview_preferences.dart';

/// Opt-in only, in the existing encrypted canonical settings owner.
class SettingsNotificationPreviewPreferences
    implements NotificationPreviewPreferences {
  const SettingsNotificationPreviewPreferences(this.settings);
  static const storageKey = 'peerlink.notification_text_preview.v1';
  final ApplicationStateBox settings;

  @override
  bool get enabled => settings.get(storageKey) == true;
  Future<bool> readEnabled() async =>
      await settings.readBoundedPath([storageKey]) == true;
  @override
  Future<void> setEnabled(bool value) => settings.put(storageKey, value);
}
