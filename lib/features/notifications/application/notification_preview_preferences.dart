// SPDX-License-Identifier: MPL-2.0
abstract interface class NotificationPreviewPreferences {
  bool get enabled;
  Future<void> setEnabled(bool value);
}
