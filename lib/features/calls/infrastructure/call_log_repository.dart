// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/calls/call_log_entry.dart';
import '../application/call_notification_decline_store.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'dart:convert';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:peerlink/core/runtime/application_persistence.dart';

part 'call_log_archive_recovery.dart';

class CallLogRepository implements CallNotificationDeclineStore {
  static const _itemsKey = 'items';
  static const _maxEntries = 200;
  static const _seenIdsKey = 'peerlink.calls.missed_seen_ids';
  static const _legacySeenAtKey = 'peerlink.calls.missed_seen_at';
  static const _pushLifecycleKey = 'incoming_push_lifecycle';
  static const _pushLifecycleLimit = 64;
  static const _pushLifecycleTtl = Duration(minutes: 2);
  static const _notificationDeclinePendingKey =
      'notification_decline_pending_v1';
  static const _notificationDeclinePendingLimit = 64;
  static const _notificationDeclinePendingTtl = Duration(hours: 24);

  final StorageService storage;

  CallLogRepository({required this.storage});

  Map<String, dynamic> _pushLifecycle(dynamic raw) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final states = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    states.removeWhere(
      (_, value) =>
          value is! Map ||
          value['at'] is! int ||
          now - (value['at'] as int) > _pushLifecycleTtl.inMilliseconds,
    );
    return states;
  }

  void _boundPushLifecycle(Map<String, dynamic> states) {
    while (states.length > _pushLifecycleLimit) {
      states.remove(states.keys.first);
    }
  }

  String _notificationDeclineKey(String peerId, String callId) =>
      '${Uri.encodeComponent(peerId)}:${Uri.encodeComponent(callId)}';

  Map<String, dynamic> _pendingNotificationDeclines(dynamic raw) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final pending = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    pending.removeWhere((_, value) {
      if (value is! Map) return true;
      final peerId = (value['peerId'] as String? ?? '').trim();
      final callId = (value['callId'] as String? ?? '').trim();
      final at = value['at'];
      return peerId.isEmpty ||
          callId.isEmpty ||
          at is! int ||
          now - at > _notificationDeclinePendingTtl.inMilliseconds;
    });
    return pending;
  }

  void _boundPendingNotificationDeclines(Map<String, dynamic> pending) {
    while (pending.length > _notificationDeclinePendingLimit) {
      pending.remove(pending.keys.first);
    }
  }

  Future<bool> rememberIncomingPush({
    required String peerId,
    required String callId,
    required String contactName,
  }) async {
    var allowed = false;
    await storage.getCalls().updateAll((box) {
      final states = _pushLifecycle(box[_pushLifecycleKey]);
      final previous = states[callId];
      final logged = _decodeItems(
        box[_itemsKey],
      ).any((item) => item['id'] == callId);
      if (!logged &&
          previous is Map &&
          previous['peerId'] == peerId &&
          previous['phase'] == 'ended' &&
          previous['handled'] != true) {
        _recordMissedInBox(
          box,
          peerId: peerId,
          callId: callId,
          contactName: contactName,
          startedAtMs: previous['at'] as int?,
        );
      }
      if (!logged && (previous is! Map || previous['phase'] == 'ringing')) {
        allowed = true;
        states[callId] = {
          'peerId': peerId,
          'contactName': contactName,
          'phase': 'ringing',
          'at': DateTime.now().millisecondsSinceEpoch,
        };
      }
      _boundPushLifecycle(states);
      box[_pushLifecycleKey] = states;
    });
    return allowed;
  }

  /// Expired accepted input becomes history without publishing a ringing state.
  Future<void> recordExpiredIncomingCall({
    required String peerId,
    required String callId,
    String contactName = '',
  }) async {
    await storage.getCalls().updateAll((box) {
      final states = _pushLifecycle(box[_pushLifecycleKey]);
      final previous = states[callId];
      if (previous is Map &&
          (previous['peerId'] != peerId ||
              previous['phase'] == 'handled' ||
              previous['handled'] == true)) {
        return;
      }
      _recordMissedInBox(
        box,
        peerId: peerId,
        callId: callId,
        contactName: contactName.isNotEmpty
            ? contactName
            : (previous is Map ? previous['contactName'] as String? ?? '' : ''),
        startedAtMs: previous is Map ? previous['at'] as int? : null,
      );
      states[callId] = {
        'peerId': peerId,
        'phase': 'ended',
        'at': DateTime.now().millisecondsSinceEpoch,
      };
      _boundPushLifecycle(states);
      box[_pushLifecycleKey] = states;
    });
  }

  void _recordMissedInBox(
    Map<String, dynamic> box, {
    required String peerId,
    required String callId,
    required String contactName,
    int? startedAtMs,
  }) {
    final items = _decodeItems(box[_itemsKey]);
    if (items.any((item) => item['id'] == callId)) return;
    final now = DateTime.now();
    final micros = int.tryParse(callId);
    items.insert(
      0,
      CallLogEntry(
        id: callId,
        peerId: peerId,
        contactName: contactName,
        direction: CallDirection.incoming,
        status: CallLogStatus.missed,
        startedAt: micros != null
            ? DateTime.fromMicrosecondsSinceEpoch(micros)
            : DateTime.fromMillisecondsSinceEpoch(
                startedAtMs ?? now.millisecondsSinceEpoch,
              ),
        endedAt: now,
        durationSeconds: 0,
      ).toJson(),
    );
    if (items.length > _maxEntries) {
      items.removeRange(_maxEntries, items.length);
    }
    box[_itemsKey] = items;
  }

  Future<bool> isIncomingPushEnded({
    required String peerId,
    required String callId,
  }) async {
    final states = _pushLifecycle(
      await storage.getCalls().readLatest(_pushLifecycleKey),
    );
    final state = states[callId];
    if (state is Map &&
        state['peerId'] == peerId &&
        state['phase'] == 'ended') {
      return true;
    }
    return (await readAll()).any(
      (entry) => entry.id == callId && entry.peerId == peerId,
    );
  }

  Future<bool> isIncomingPushDeclined({
    required String peerId,
    required String callId,
  }) async => (await readAll()).any(
    (entry) =>
        entry.id == callId &&
        entry.peerId == peerId &&
        entry.status == CallLogStatus.declined,
  );

  /// Claims only a known unanswered invite. Retrying the same notification
  /// action is safe; accepted, remotely ended and unrelated calls are excluded.
  ///
  /// Pending transport delivery is stored independently from the short-lived
  /// incoming-push lifecycle so native Job retry exhaustion cannot lose it.
  @override
  Future<bool> declineIncomingPush({
    required String peerId,
    required String callId,
  }) async {
    var claimed = false;
    await storage.getCalls().updateAll((box) {
      final states = _pushLifecycle(box[_pushLifecycleKey]);
      final previous = states[callId];
      final items = _decodeItems(box[_itemsKey]);
      final pending = _pendingNotificationDeclines(
        box[_notificationDeclinePendingKey],
      );
      if (previous is! Map || previous['peerId'] != peerId) {
        return;
      }

      final now = DateTime.now();
      final pendingKey = _notificationDeclineKey(peerId, callId);
      if (previous['notificationDeclinePending'] == true) {
        pending[pendingKey] = {
          'peerId': peerId,
          'callId': callId,
          'at': previous['at'] is int
              ? previous['at']
              : now.millisecondsSinceEpoch,
        };
        _boundPendingNotificationDeclines(pending);
        box[_notificationDeclinePendingKey] = pending;
        claimed = true;
        return;
      }

      if (previous['phase'] != 'ringing' ||
          items.any((item) => item['id'] == callId)) {
        return;
      }

      items.insert(
        0,
        CallLogEntry(
          id: callId,
          peerId: peerId,
          contactName: previous['contactName'] as String? ?? '',
          direction: CallDirection.incoming,
          status: CallLogStatus.declined,
          startedAt: DateTime.fromMillisecondsSinceEpoch(previous['at'] as int),
          endedAt: now,
          durationSeconds: 0,
        ).toJson(),
      );
      if (items.length > _maxEntries) {
        items.removeRange(_maxEntries, items.length);
      }
      box[_itemsKey] = items;
      states[callId] = {
        ...previous,
        'phase': 'ended',
        'notificationDeclinePending': true,
        'at': now.millisecondsSinceEpoch,
      };
      pending[pendingKey] = {
        'peerId': peerId,
        'callId': callId,
        'at': now.millisecondsSinceEpoch,
      };
      _boundPendingNotificationDeclines(pending);
      box[_pushLifecycleKey] = states;
      box[_notificationDeclinePendingKey] = pending;
      claimed = true;
    });
    return claimed;
  }

  @override
  Future<void> completeNotificationDecline({
    required String peerId,
    required String callId,
  }) async {
    await storage.getCalls().updateAll((box) {
      final states = _pushLifecycle(box[_pushLifecycleKey]);
      final state = states[callId];
      if (state is Map && state['peerId'] == peerId) {
        states[callId] = {...state}..remove('notificationDeclinePending');
      }
      final pending = _pendingNotificationDeclines(
        box[_notificationDeclinePendingKey],
      )..remove(_notificationDeclineKey(peerId, callId));
      box[_pushLifecycleKey] = states;
      box[_notificationDeclinePendingKey] = pending;
    });
  }

  @override
  Future<List<PendingCallNotificationDecline>>
  loadPendingNotificationDeclines() async {
    var result = <PendingCallNotificationDecline>[];
    await storage.getCalls().updateAll((box) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final pending = _pendingNotificationDeclines(
        box[_notificationDeclinePendingKey],
      );

      // Compatibility recovery for pending flags written before the dedicated
      // durable registry existed. Read raw lifecycle data before its two-minute
      // pruning is applied.
      final rawStates = box[_pushLifecycleKey];
      if (rawStates is Map) {
        for (final entry in rawStates.entries) {
          final state = entry.value;
          if (state is! Map || state['notificationDeclinePending'] != true) {
            continue;
          }
          final peerId = (state['peerId'] as String? ?? '').trim();
          final callId = entry.key.toString().trim();
          final at = state['at'];
          if (peerId.isEmpty ||
              callId.isEmpty ||
              at is! int ||
              now - at > _notificationDeclinePendingTtl.inMilliseconds) {
            continue;
          }
          pending[_notificationDeclineKey(peerId, callId)] = {
            'peerId': peerId,
            'callId': callId,
            'at': at,
          };
        }
      }

      _boundPendingNotificationDeclines(pending);
      box[_notificationDeclinePendingKey] = pending;
      result = pending.values
          .whereType<Map>()
          .map(
            (value) => (
              peerId: (value['peerId'] as String).trim(),
              callId: (value['callId'] as String).trim(),
            ),
          )
          .toList(growable: false);
    });
    return result;
  }

  Future<void> markIncomingPushHandled({
    required String peerId,
    required String callId,
  }) async {
    await storage.getCalls().update(_pushLifecycleKey, (raw) {
      final states = _pushLifecycle(raw);
      final state = states[callId];
      if (state is! Map ||
          (state['peerId'] == peerId && state['phase'] == 'ringing')) {
        states[callId] = {
          if (state is Map) ...state,
          'peerId': peerId,
          'phase': 'handled',
          'at': DateTime.now().millisecondsSinceEpoch,
        };
      }
      _boundPushLifecycle(states);
      return states;
    });
  }

  /// Remote cancellation and missed history commit together across isolates.
  /// Only a known, unanswered invite can create a missed entry.
  Future<void> finishIncomingPush({
    required String peerId,
    required String callId,
  }) async {
    await storage.getCalls().updateAll((box) {
      final now = DateTime.now();
      final states = _pushLifecycle(box[_pushLifecycleKey]);
      final previous = states[callId];
      if (previous is Map && previous['peerId'] != peerId) return;
      if (previous is Map && previous['phase'] == 'ringing') {
        _recordMissedInBox(
          box,
          peerId: peerId,
          callId: callId,
          contactName: previous['contactName'] as String? ?? '',
          startedAtMs: previous['at'] as int?,
        );
      }
      states[callId] = {
        'peerId': peerId,
        'phase': 'ended',
        if (previous is Map &&
            (previous['phase'] == 'handled' || previous['handled'] == true))
          'handled': true,
        'at': now.millisecondsSinceEpoch,
      };
      _boundPushLifecycle(states);
      box[_pushLifecycleKey] = states;
    });
  }

  Future<List<CallLogEntry>> readAll() async {
    final raw = await storage.getCalls().readLatest(_itemsKey);
    if (raw is! List) {
      return <CallLogEntry>[];
    }
    return raw
        .whereType<Map>()
        .map((item) => CallLogEntry.fromJson(Map<String, dynamic>.from(item)))
        .toList(growable: false);
  }

  Future<void> prepend(CallLogEntry entry) async {
    await storage.getCalls().update(_itemsKey, (raw) {
      final items = _decodeItems(raw);
      items.removeWhere((item) => item['id'] == entry.id);
      items.insert(0, entry.toJson());
      if (items.length > _maxEntries) {
        items.removeRange(_maxEntries, items.length);
      }
      return items;
    });
  }

  List<Map<String, dynamic>> _decodeItems(dynamic raw) => raw is List
      ? raw
            .whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList()
      : <Map<String, dynamic>>[];

  Future<int> loadMissedCallsBadgeCount() async {
    final entries = await readAll();
    final settings = storage.getSettings();
    final rawIds = await settings.readLatest(_seenIdsKey);
    final ids = rawIds is List ? rawIds.whereType<String>().toSet() : null;
    final rawSeenAt = ids == null
        ? await settings.readLatest(_legacySeenAtKey)
        : null;
    final seenAt = rawSeenAt is String ? DateTime.tryParse(rawSeenAt) : null;
    return _countMissed(entries, ids, seenAt);
  }

  /// Read-only, capped adapter. All three inputs share the caller's snapshot.
  static int loadMissedCallsBadgeCountInSnapshot(sqlite.Database db) {
    Object? read(String box, String key) =>
        CanonicalApplicationState.readSnapshotPath(db, box, [
          key,
        ], maxNodes: 4096);
    final raw = CanonicalApplicationState.readSnapshotPath(
      db,
      'peerlink.calls',
      [_itemsKey],
      maxNodes: 4096,
      listItemFields: const {'id', 'direction', 'status', 'endedAt'},
    );
    if (raw is List && raw.length > _maxEntries) {
      throw StateError('Application state exceeds bounded admission');
    }
    if (raw != null && raw is! List) {
      throw StateError('Invalid bounded calls history');
    }
    final entries = (raw as List? ?? const []).map((item) {
      if (item is! Map ||
          item['id'] is! String ||
          !['incoming', 'outgoing'].contains(item['direction']) ||
          !CallLogStatus.values.any((value) => value.name == item['status']) ||
          item['endedAt'] is! String ||
          DateTime.tryParse(item['endedAt'] as String) == null) {
        throw StateError('Invalid calls entry');
      }
      return CallLogEntry.fromJson(Map<String, dynamic>.from(item));
    });
    final rawIds = read('peerlink.settings', _seenIdsKey);
    if (rawIds != null &&
        (rawIds is! List ||
            rawIds.length > _maxEntries ||
            rawIds.any((id) => id is! String))) {
      throw StateError('Invalid calls seen state');
    }
    final ids = (rawIds as List?)?.cast<String>().toSet();
    final rawSeenAt = ids == null
        ? read('peerlink.settings', _legacySeenAtKey)
        : null;
    final seenAt = rawSeenAt == null
        ? null
        : DateTime.parse(rawSeenAt as String);
    return _countMissed(entries, ids, seenAt);
  }

  static int _countMissed(
    Iterable<CallLogEntry> entries,
    Set<String>? ids,
    DateTime? seenAt,
  ) {
    return entries
        .where(
          (entry) =>
              entry.status == CallLogStatus.missed &&
              entry.direction == CallDirection.incoming &&
              (ids != null
                  ? !ids.contains(entry.id)
                  : seenAt == null || entry.endedAt.isAfter(seenAt)),
        )
        .length;
  }

  Future<void> markMissedCallsSeen() async {
    // Snapshot IDs rather than wall-clock time: a late persisted call remains
    // unseen even when its endedAt predates opening the Calls tab.
    final entries = await readAll();
    await storage.getSettings().update(_seenIdsKey, (raw) {
      final ids = raw is List ? raw.whereType<String>().toSet() : <String>{};
      ids.addAll(
        entries
            .where(
              (entry) =>
                  entry.status == CallLogStatus.missed &&
                  entry.direction == CallDirection.incoming,
            )
            .map((entry) => entry.id),
      );
      // Only IDs still present in bounded history need to be retained.
      ids.retainAll(entries.map((entry) => entry.id));
      return ids.toList(growable: false);
    });
  }

  Future<void> deleteById(String id) async {
    if (id.trim().isEmpty) {
      return;
    }

    await storage.getCalls().update(_itemsKey, (raw) {
      final items = _decodeItems(raw);
      items.removeWhere((item) => item['id'] == id);
      return items;
    });
  }
}
