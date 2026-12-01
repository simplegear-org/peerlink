// SPDX-License-Identifier: MPL-2.0

/// Timestamp shared by chat previews and message rows.
///
/// Calendar boundaries are compared in the device's local time zone, not by
/// elapsed hours (which mislabels yesterday around midnight).
String formatChatTimestamp(DateTime timestamp, {DateTime? now}) {
  final local = timestamp.toLocal();
  final today = (now ?? DateTime.now()).toLocal();
  String two(int value) => value.toString().padLeft(2, '0');

  if (local.year == today.year &&
      local.month == today.month &&
      local.day == today.day) {
    return '${two(local.hour)}:${two(local.minute)}';
  }
  if (local.year == today.year) {
    return '${two(local.day)}.${two(local.month)}';
  }
  return '${two(local.day)}.${two(local.month)}.${local.year}';
}
