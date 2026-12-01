// SPDX-License-Identifier: MPL-2.0
part of 'call_log_repository.dart';

class CallLogArchivePlan {
  CallLogArchivePlan(
    List<Map<String, dynamic>> items,
    List<String> seen,
    this.added,
  ) : items = List.unmodifiable(
        items.map((e) => Map<String, dynamic>.unmodifiable(e)),
      ),
      importedMissedIds = List.unmodifiable(seen);
  final List<Map<String, dynamic>> items;
  final List<String> importedMissedIds;
  final int added;
}

/// Explicit offline history recovery only. No notification, call lifecycle,
/// signaling, current-status overwrite or replay of archived OS actions.
extension CallLogArchiveRecovery on CallLogRepository {
  static CallLogArchivePlan? reconcile({
    required Map<String, dynamic> current,
    required Map<String, dynamic> historical,
    required DateTime now,
  }) {
    List<Map<String, dynamic>>? decode(Object? raw, {required int limit}) {
      if (raw == null) return [];
      if (raw is! List || raw.length > limit) {
        return null;
      }
      final result = <Map<String, dynamic>>[];
      for (final value in raw) {
        if (value is! Map) return null;
        final row = Map<String, dynamic>.from(value);
        if (row['id'] is! String ||
            (row['id'] as String).isEmpty ||
            row['peerId'] is! String ||
            (row['peerId'] as String).isEmpty ||
            !const {'incoming', 'outgoing'}.contains(row['direction']) ||
            !CallLogStatus.values.any((e) => e.name == row['status']) ||
            row['startedAt'] is! String ||
            DateTime.tryParse(row['startedAt'] as String) == null ||
            row['endedAt'] is! String ||
            DateTime.tryParse(row['endedAt'] as String) == null ||
            row['durationSeconds'] != null && row['durationSeconds'] is! int) {
          return null;
        }
        result.add(row);
      }
      return result;
    }

    final active = decode(
      current[CallLogRepository._itemsKey],
      limit: 2 * CallLogRepository._maxEntries,
    );
    final old = decode(
      historical[CallLogRepository._itemsKey],
      limit: CallLogRepository._maxEntries,
    );
    if (active == null || old == null) return null;
    for (final entry in historical.entries) {
      if (entry.key == CallLogRepository._itemsKey ||
          jsonEncode(current[entry.key]) == jsonEncode(entry.value)) {
        continue;
      }
      final ttl = entry.key == CallLogRepository._pushLifecycleKey
          ? CallLogRepository._pushLifecycleTtl
          : entry.key == CallLogRepository._notificationDeclinePendingKey
          ? CallLogRepository._notificationDeclinePendingTtl
          : null;
      if (ttl == null || entry.value is! Map) return null;
      for (final item in (entry.value as Map).values) {
        if (item is! Map ||
            item['at'] is! int ||
            now.millisecondsSinceEpoch - (item['at'] as int) <=
                ttl.inMilliseconds) {
          return null;
        }
      }
    }
    final items = {for (final e in active) e['id'] as String: e};
    final seen = <String>[];
    var added = 0;
    for (final entry in old) {
      final existing = items[entry['id']];
      if (existing != null) {
        if (existing['peerId'] != entry['peerId']) return null;
        continue;
      }
      items[entry['id'] as String] = entry;
      added++;
      if (entry['status'] == 'missed' && entry['direction'] == 'incoming') {
        seen.add(entry['id'] as String);
      }
    }
    // Do not trim unique archive history merely to satisfy the runtime cap.
    if (items.length > 2 * CallLogRepository._maxEntries) return null;
    final sorted = items.values.toList()
      ..sort(
        (a, b) => DateTime.parse(
          b['endedAt'] as String,
        ).compareTo(DateTime.parse(a['endedAt'] as String)),
      );
    return CallLogArchivePlan(sorted, seen, added);
  }
}
