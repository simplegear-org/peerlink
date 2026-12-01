// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';

import 'contact_name_resolver.dart';
import 'application_persistence.dart';
import 'app_file_logger.dart';
import 'structured_diagnostic.dart';

class StorageServiceMigrations {
  const StorageServiceMigrations({
    required this.boxes,
    required this.contactsBoxName,
    required this.settingsBoxName,
    required this.groupMetaBoxName,
    required this.groupKeysBoxName,
    required this.legacyChatsStorageKey,
    required this.chatPageSize,
    required this.legacyGroupMetaSettingsKey,
    required this.legacyGroupKeysSettingsKey,
    required this.legacyGroupKeyVersionsSettingsKey,
    required this.groupKeyStoragePrefix,
    required this.groupKeyVersionStoragePrefix,
    required this.groupMetaStateKey,
    required this.boxKeyFor,
    required this.readBox,
    required this.readLegacyBox,
    required this.deleteBox,
    required this.deleteLegacyBox,
    required this.persistBox,
    required this.getChatSummary,
    required this.loadAllChatSummaries,
    required this.saveChatSummaryMap,
    required this.loadConversationHeads,
    required this.readChatMessages,
    required this.writeChatMessages,
    this.migrateGroupKeys = true,
  });

  final Map<String, Map<String, dynamic>> boxes;
  final String contactsBoxName;
  final String settingsBoxName;
  final String groupMetaBoxName;
  final String groupKeysBoxName;
  final String legacyChatsStorageKey;
  final int chatPageSize;
  final String legacyGroupMetaSettingsKey;
  final String legacyGroupKeysSettingsKey;
  final String legacyGroupKeyVersionsSettingsKey;
  final String groupKeyStoragePrefix;
  final String groupKeyVersionStoragePrefix;
  final bool migrateGroupKeys;
  final String groupMetaStateKey;
  final String Function(String boxName) boxKeyFor;
  final Future<String?> Function(String key) readBox;
  final Future<String?> Function(String key) readLegacyBox;
  final Future<void> Function(String key) deleteBox;
  final Future<void> Function(String key) deleteLegacyBox;
  final Future<void> Function(String boxName) persistBox;
  final Future<Map<String, dynamic>?> Function(String peerId) getChatSummary;
  final Future<List<Map<String, dynamic>>> Function() loadAllChatSummaries;
  final Future<void> Function(String peerId, Map<String, dynamic> json)
  saveChatSummaryMap;
  final Future<List<Map<String, dynamic>>> Function() loadConversationHeads;
  final Future<List<Map<String, dynamic>>> Function(String peerId)
  readChatMessages;
  final Future<void> Function(
    String peerId,
    List<Map<String, dynamic>> messages,
  )
  writeChatMessages;

  /// Loads application boxes and the injected platform group-secret box.
  /// Persistence failures propagate; headless does not import legacy sources.
  Future<void> loadFromFileStorage() async {
    final boxNames = List<String>.from(boxes.keys);
    for (final boxName in boxNames) {
      try {
        final raw = await readBox(boxKeyFor(boxName));
        if (raw == null || raw.isEmpty) {
          continue;
        }

        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          boxes[boxName] = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {
        rethrow;
      }
    }
  }

  /// Foreground-only migration of mutable legacy boxes. The secure source is
  /// removed only after a canonical commit and semantic read-back validation.
  Future<void> importLegacyBoxes() async {
    for (final boxName in List<String>.from(boxes.keys)) {
      final key = boxKeyFor(boxName);
      if (await readBox(key) != null) continue;
      final raw = await readLegacyBox(key);
      if (raw == null || raw.isEmpty) continue;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) continue;

      boxes[boxName] = Map<String, dynamic>.from(decoded);
      await persistBox(boxName);
      final committed = await readBox(key);
      if (committed == null ||
          !CanonicalApplicationState.sameState(
            jsonDecode(committed),
            decoded,
          )) {
        throw StateError('Legacy box validation failed for $boxName');
      }
      await deleteLegacyBox(key);
    }
  }

  Future<void> migrateLegacyChatsToSqlite() async {
    final raw =
        await readBox(legacyChatsStorageKey) ??
        await readLegacyBox(legacyChatsStorageKey);
    if (raw == null || raw.isEmpty) {
      return;
    }

    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      // Classified below; raw input is never included in diagnostics.
    }
    if (decoded is! Map<String, dynamic>) {
      _recordSkippedLegacyContent();
      await deleteBox(legacyChatsStorageKey);
      await deleteLegacyBox(legacyChatsStorageKey);
      return;
    }
    if (decoded.isEmpty) {
      await deleteBox(legacyChatsStorageKey);
      await deleteLegacyBox(legacyChatsStorageKey);
      return;
    }

    var groupMetaChanged = false;
    for (final entry in decoded.entries) {
      try {
        final value = entry.value;
        if (value is! Map) {
          _recordSkippedLegacyContent();
          continue;
        }

        final legacyChat = Map<String, dynamic>.from(value);
        final peerId = legacyChat['peerId'] as String? ?? entry.key;
        if (peerId.trim().isEmpty) {
          _recordSkippedLegacyContent();
          continue;
        }
        groupMetaChanged =
            _preserveLegacyGroupMeta(peerId, legacyChat) || groupMetaChanged;
        await _migrateLegacyChatMessages(peerId, legacyChat);
        final existing = await getChatSummary(peerId);
        if (_shouldSkipLegacyChatMigration(existing, legacyChat)) {
          continue;
        }

        await saveChatSummaryMap(peerId, legacyChat);
        if (await getChatSummary(peerId) == null) {
          throw StateError('Legacy chat commit validation failed');
        }
      } on FormatException {
        _recordSkippedLegacyContent();
      } on TypeError {
        _recordSkippedLegacyContent();
      }
    }

    if (groupMetaChanged) {
      await persistBox(groupMetaBoxName);
    }

    await deleteBox(legacyChatsStorageKey);
    await deleteLegacyBox(legacyChatsStorageKey);
  }

  void _recordSkippedLegacyContent() {
    AppFileLogger.context.event(
      DiagnosticEventCode.migrationRecovery,
      DiagnosticComponent.storage,
      DiagnosticStage.recovery,
      DiagnosticResult.success,
      reason: DiagnosticReason.migrationRecordSkipped,
      checkpoint: DiagnosticCheckpoint.storageMaintenance,
      count: 1,
    );
  }

  bool _preserveLegacyGroupMeta(
    String peerId,
    Map<String, dynamic> legacyChat,
  ) {
    final isGroup =
        legacyChat['isGroup'] == true || peerId.trim().startsWith('group:');
    if (!isGroup) {
      return false;
    }

    final groupMeta = boxes[groupMetaBoxName];
    if (groupMeta == null) {
      return false;
    }
    final currentState = groupMeta[groupMetaStateKey];
    final nextState = currentState is Map
        ? Map<String, dynamic>.from(currentState)
        : <String, dynamic>{};
    final current = nextState[peerId];
    final next = current is Map
        ? Map<String, dynamic>.from(current)
        : <String, dynamic>{};
    var changed = current is! Map;

    void preserve(String key) {
      final value = legacyChat[key];
      if (value == null || next[key] != null) {
        return;
      }
      if (value is String && value.trim().isEmpty) {
        return;
      }
      next[key] = value;
      changed = true;
    }

    if (next['isGroup'] != true) {
      next['isGroup'] = true;
      changed = true;
    }
    preserve('name');
    preserve('ownerPeerId');
    preserve('memberPeerIds');
    preserve('adminPeerIds');
    preserve('avatarPath');
    if (!changed) {
      return false;
    }
    nextState[peerId] = next;
    groupMeta[groupMetaStateKey] = nextState;
    return true;
  }

  Future<void> repairChatSummariesFromMessages() async {
    try {
      final heads = await loadConversationHeads();
      for (final head in heads) {
        final peerId = head['peerId'] as String?;
        if (peerId == null || peerId.isEmpty) {
          continue;
        }

        final existing = await getChatSummary(peerId);
        if (!_needsSummaryRepair(existing)) {
          continue;
        }

        final messages = await readChatMessages(peerId);
        final unreadCount = messages.where((message) {
          final incoming = message['incoming'] as bool? ?? false;
          final isRead = message['isRead'] as bool? ?? true;
          return incoming && !isRead;
        }).length;

        await saveChatSummaryMap(peerId, <String, dynamic>{
          'peerId': peerId,
          'name': _contactNameFor(peerId),
          'unreadCount': unreadCount,
          'messagesLoaded': false,
          'hasMoreMessages': messages.length > chatPageSize,
          'lastMessage': head,
        });
      }
    } catch (_) {
      // Diagnostics disabled.
    }
  }

  Future<void> pruneLargeEmbeddedMedia() async {
    final summaries = await loadAllChatSummaries();
    for (final summary in summaries) {
      final peerId = summary['peerId'] as String?;
      if (peerId == null || peerId.isEmpty) {
        continue;
      }

      final messages = await readChatMessages(peerId);
      var changed = false;
      for (final message in messages) {
        final embedded = message['fileDataBase64'] as String?;
        if (embedded != null && embedded.isNotEmpty) {
          message['fileDataBase64'] = null;
          changed = true;
        }
      }

      if (changed) {
        await writeChatMessages(peerId, messages);
      }
    }
  }

  Future<void> migrateLegacyGroupStorageFromSettings() async {
    final settings = boxes[settingsBoxName];
    final groupMeta = boxes[groupMetaBoxName];
    final groupKeys = boxes[groupKeysBoxName];
    if (settings == null || groupMeta == null || groupKeys == null) {
      return;
    }

    var settingsChanged = false;
    var groupMetaChanged = false;
    var groupKeysChanged = false;

    final legacyMeta = settings[legacyGroupMetaSettingsKey];
    if (legacyMeta is Map) {
      final current = groupMeta[groupMetaStateKey];
      final merged = current is Map
          ? Map<String, dynamic>.from(current)
          : <String, dynamic>{};
      var mergedChanged = current is! Map;
      for (final entry in legacyMeta.entries) {
        if (entry.key is! String || merged.containsKey(entry.key)) {
          continue;
        }
        merged[entry.key as String] = entry.value;
        mergedChanged = true;
      }
      if (mergedChanged) {
        groupMeta[groupMetaStateKey] = merged;
        groupMetaChanged = true;
      }
    }
    if (settings.remove(legacyGroupMetaSettingsKey) != null) {
      settingsChanged = true;
    }

    // Production sources must be validated together before dropping any pair.
    if (!migrateGroupKeys) {
      if (groupMetaChanged) await persistBox(groupMetaBoxName);
      if (settingsChanged) await persistBox(settingsBoxName);
      return;
    }

    final legacyGroupKeys = settings[legacyGroupKeysSettingsKey];
    if (legacyGroupKeys is Map &&
        groupKeys[legacyGroupKeysSettingsKey] == null) {
      groupKeys[legacyGroupKeysSettingsKey] = Map<String, dynamic>.from(
        legacyGroupKeys,
      );
      groupKeysChanged = true;
    }
    if (settings.remove(legacyGroupKeysSettingsKey) != null) {
      settingsChanged = true;
    }

    final legacyGroupVersions = settings[legacyGroupKeyVersionsSettingsKey];
    if (legacyGroupVersions is Map &&
        groupKeys[legacyGroupKeyVersionsSettingsKey] == null) {
      groupKeys[legacyGroupKeyVersionsSettingsKey] = Map<String, dynamic>.from(
        legacyGroupVersions,
      );
      groupKeysChanged = true;
    }
    if (settings.remove(legacyGroupKeyVersionsSettingsKey) != null) {
      settingsChanged = true;
    }

    final keysToMove = settings.keys
        .where(
          (key) =>
              key.startsWith(groupKeyStoragePrefix) ||
              key.startsWith(groupKeyVersionStoragePrefix),
        )
        .toList(growable: false);

    for (final key in keysToMove) {
      final value = settings[key];
      if (groupKeys[key] == null && value != null) {
        groupKeys[key] = value;
        groupKeysChanged = true;
      }
      settings.remove(key);
      settingsChanged = true;
    }

    if (groupMetaChanged) {
      await persistBox(groupMetaBoxName);
    }
    if (groupKeysChanged) {
      await persistBox(groupKeysBoxName);
    }
    if (settingsChanged) {
      await persistBox(settingsBoxName);
    }
  }

  Future<void> _migrateLegacyChatMessages(
    String peerId,
    Map<String, dynamic> legacyChat,
  ) async {
    final rawMessages = legacyChat['messages'];
    if (rawMessages is! List || rawMessages.isEmpty) {
      return;
    }

    final legacyMessages = <Map<String, dynamic>>[];
    for (final rawMessage in rawMessages) {
      try {
        if (rawMessage is Map<String, dynamic>) {
          legacyMessages.add(
            _normalizeLegacyChatMessage(
              peerId,
              Map<String, dynamic>.from(rawMessage),
            ),
          );
        } else {
          _recordSkippedLegacyContent();
        }
      } on TypeError {
        _recordSkippedLegacyContent();
      } on FormatException {
        _recordSkippedLegacyContent();
      }
    }
    if (legacyMessages.isEmpty) {
      return;
    }

    final existingMessages = await readChatMessages(peerId);
    if (_shouldSkipLegacyMessagesMigration(existingMessages, legacyMessages)) {
      return;
    }

    await writeChatMessages(peerId, legacyMessages);
  }

  bool _shouldSkipLegacyMessagesMigration(
    List<Map<String, dynamic>> existingMessages,
    List<Map<String, dynamic>> legacyMessages,
  ) {
    if (existingMessages.isEmpty) {
      return false;
    }

    final existingLast = existingMessages.isEmpty
        ? null
        : existingMessages.last;
    final legacyLast = legacyMessages.isEmpty ? null : legacyMessages.last;
    final existingLastId = existingLast?['id'] as String?;
    final legacyLastId = legacyLast?['id'] as String?;
    final existingLastTime = DateTime.tryParse(
      existingLast?['timestamp'] as String? ?? '',
    );
    final legacyLastTime = DateTime.tryParse(
      legacyLast?['timestamp'] as String? ?? '',
    );

    if (existingMessages.length >= legacyMessages.length &&
        existingLastId != null &&
        existingLastId == legacyLastId) {
      return true;
    }

    if (existingLastTime != null &&
        legacyLastTime != null &&
        existingLastTime.isAfter(legacyLastTime)) {
      return true;
    }

    return false;
  }

  Map<String, dynamic> _normalizeLegacyChatMessage(
    String peerId,
    Map<String, dynamic> message,
  ) {
    if (message['id'] is! String ||
        (message['id'] as String).isEmpty ||
        (message['timestamp'] != null && message['timestamp'] is! String)) {
      throw const FormatException('Invalid legacy message fields');
    }
    message['peerId'] =
        (message['peerId'] as String?)?.trim().isNotEmpty == true
        ? message['peerId']
        : peerId;
    return message;
  }

  bool _shouldSkipLegacyChatMigration(
    Map<String, dynamic>? existing,
    Map<String, dynamic> legacyChat,
  ) {
    if (existing == null) {
      return false;
    }

    final rawLast = legacyChat['lastMessage'];
    final legacyTime = rawLast is Map<String, dynamic>
        ? DateTime.tryParse(rawLast['timestamp'] as String? ?? '')
        : null;
    final existingLast = existing['lastMessage'];
    final existingTime = existingLast is Map<String, dynamic>
        ? DateTime.tryParse(existingLast['timestamp'] as String? ?? '')
        : null;
    return existingTime != null &&
        (legacyTime == null || !legacyTime.isAfter(existingTime));
  }

  bool _needsSummaryRepair(Map<String, dynamic>? existing) {
    final existingName = existing?['name'] as String?;
    return existing == null ||
        existing['lastMessage'] == null ||
        existingName == null ||
        existingName.trim().isEmpty;
  }

  String _contactNameFor(String peerId) {
    return ContactNameResolver.resolveFromMap(
      boxes[contactsBoxName],
      peerId: peerId,
    );
  }
}
