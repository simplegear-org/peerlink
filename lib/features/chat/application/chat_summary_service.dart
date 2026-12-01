// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/media_path_codec.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/chat/application/group_admin_delegation_validator.dart';

class ChatSummaryService {
  static const String groupMetaStorageKey = 'state.v1';
  static const String legacyGroupMetaStorageKey = 'peerlink.group_meta.v1';
  static const String ownDelegationsStorageKey = 'group_admin_delegations.v1';

  final MediaPathCodec? mediaPaths;
  final ChatSummaryStore summaryStore;
  final ApplicationStateBox settingsBox;
  final ApplicationStateBox groupMetaBox;
  final String Function()? localPeerIdProvider;
  final Future<void> Function(String, Set<String>, Set<String>)?
  membershipChanged;
  final Map<String, Map<String, dynamic>> _groupMetaByGroupId =
      <String, Map<String, dynamic>>{};

  ChatSummaryService({
    required this.summaryStore,
    required this.settingsBox,
    required this.groupMetaBox,
    this.localPeerIdProvider,
    this.membershipChanged,
    this.mediaPaths,
  });

  void loadGroupMetaFromSettings() {
    _groupMetaByGroupId.clear();
    final raw =
        groupMetaBox.get(groupMetaStorageKey) ??
        settingsBox.get(legacyGroupMetaStorageKey);
    if (raw is! Map) {
      return;
    }
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || key.trim().isEmpty) {
        continue;
      }
      if (value is Map<String, dynamic>) {
        _groupMetaByGroupId[key] = Map<String, dynamic>.from(value);
      } else if (value is Map) {
        _groupMetaByGroupId[key] = Map<String, dynamic>.from(value);
      }
    }
    for (final meta in _groupMetaByGroupId.values) {
      if (mediaPaths != null) {
        meta['avatarPath'] = mediaPaths!.resolve(meta['avatarPath'] as String?);
      }
    }
  }

  /// Select one current SQLCipher record after the authenticated group ID is
  /// known. StorageService retains admission, size bounds and lifetime ownership.
  Future<void> loadGroupMetaFor(
    String groupId, {
    required int maxMembers,
  }) async {
    _groupMetaByGroupId.clear();
    final meta = await groupMetaBox.readBoundedPath([
      groupMetaStorageKey,
      groupId,
    ]);
    if (meta == null) return;
    if (meta is! Map ||
        !_fitsLocalProjection(meta, 64 * 1024) ||
        meta.length > 32 ||
        ['memberPeerIds', 'adminPeerIds'].any(
          (key) => meta[key] is List && (meta[key] as List).length > maxMembers,
        ) ||
        (meta['adminDelegations'] is Map &&
            (meta['adminDelegations'] as Map).length > maxMembers)) {
      throw StateError('Group metadata exceeds bounded admission');
    }
    _groupMetaByGroupId[groupId] = Map<String, dynamic>.from(meta);
  }

  /// Select the committed group authority across Runner/headless connections.
  Future<Chat?> readCurrentGroupAuthority(String groupId) async {
    final raw = await groupMetaBox.readBoundedPath([
      groupMetaStorageKey,
      groupId,
    ]);
    if (raw is! Map || raw['isGroup'] != true || raw['deletedAtMs'] != null) {
      return null;
    }
    return Chat.fromJson({
      ...Map<String, dynamic>.from(raw),
      'peerId': groupId,
      'name': raw['name'] is String ? raw['name'] : groupId,
    });
  }

  // Conservative UTF-8/JSON upper bound, evaluated before copying nested
  // collections. Stops early on oversized/deep/corrupt persisted state.
  static bool _fitsLocalProjection(Object? value, int budget) {
    var remaining = budget;
    bool visit(Object? item, int depth) {
      if (depth > 8 || remaining <= 0) return false;
      remaining -= 8;
      if (item is String) {
        remaining -= item.length * 6;
      } else if (item is Map) {
        for (final entry in item.entries) {
          if (!visit(entry.key, depth + 1) || !visit(entry.value, depth + 1)) {
            return false;
          }
        }
      } else if (item is List) {
        for (final entry in item) {
          if (!visit(entry, depth + 1)) return false;
        }
      } else if (item != null && item is! num && item is! bool) {
        return false;
      }
      return remaining >= 0;
    }

    return visit(value, 0);
  }

  Map<String, dynamic> _durableMeta(Map<String, dynamic> meta) =>
      Map<String, dynamic>.from(meta)
        ..['avatarPath'] =
            mediaPaths?.encode(meta['avatarPath'] as String?) ??
            meta['avatarPath'];

  Future<void> persistGroupMetaToSettings() async {
    await groupMetaBox.put(
      groupMetaStorageKey,
      _groupMetaByGroupId.map((id, meta) => MapEntry(id, _durableMeta(meta))),
    );
  }

  Future<void> _commitGroupMeta(
    String groupId,
    Map<String, dynamic>? meta,
  ) async {
    final previous = _groupMetaByGroupId[groupId]?['memberPeerIds'];
    final next = meta?['deletedAtMs'] != null
        ? const <String>[]
        : meta?['memberPeerIds'];
    if (previous is List &&
        (next == null ||
            next is List &&
                !_sameMembers(
                  _normalizeMemberPeerIds(previous.cast<String>()),
                  _normalizeMemberPeerIds(next.cast<String>()),
                ))) {
      await membershipChanged?.call(
        groupId,
        _normalizeMemberPeerIds(previous.cast<String>()).toSet(),
        (next as List?)?.cast<String>().toSet() ?? {},
      );
    }
    await groupMetaBox.update(groupMetaStorageKey, (raw) {
      final next = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};
      if (meta == null) {
        next.remove(groupId);
      } else {
        final committed = next[groupId];
        final proposedRevision = meta['delegationVersion'];
        if (committed is Map &&
            committed['deletedAtMs'] == null &&
            proposedRevision is int &&
            committed['delegationVersion'] is int &&
            proposedRevision < (committed['delegationVersion'] as int)) {
          throw const InboundStopped(
            InboundRunStatus.retryRequired,
            reason: DiagnosticReason.groupKeyRepairMembershipChanged,
          );
        }
        next[groupId] = _durableMeta(meta);
      }
      return next;
    });
    if (meta == null) {
      _groupMetaByGroupId.remove(groupId);
    } else {
      _groupMetaByGroupId[groupId] = meta;
    }
  }

  bool isGroupDeleted(String groupId) {
    final rawDeletedAt = _groupMetaByGroupId[groupId]?['deletedAtMs'];
    if (rawDeletedAt is int) {
      return rawDeletedAt > 0;
    }
    if (rawDeletedAt is num) {
      return rawDeletedAt.toInt() > 0;
    }
    return false;
  }

  bool isKnownGroupChat(String peerId, {Chat? loadedChat}) {
    final meta = _groupMetaByGroupId[peerId];
    return loadedChat?.isGroup == true ||
        Chat.isGroupLikePeerId(peerId) ||
        meta?['isGroup'] == true;
  }

  Set<String> knownGroupIds() {
    return _groupMetaByGroupId.entries
        .where((entry) => entry.value['isGroup'] == true)
        .map((entry) => entry.key.trim())
        .where((groupId) => groupId.isNotEmpty)
        .toSet();
  }

  Chat? knownGroupChat(String groupId) {
    final meta = _groupMetaByGroupId[groupId];
    if (meta == null || meta['isGroup'] != true) {
      return null;
    }
    final name = (meta['name'] as String?)?.trim();
    final rawMembers = meta['memberPeerIds'];
    final members = rawMembers is List
        ? rawMembers
              .whereType<String>()
              .map((item) => item.trim())
              .where((item) => item.isNotEmpty)
              .toSet()
              .toList(growable: false)
        : <String>[];
    members.sort();
    return Chat(
      peerId: groupId,
      name: name != null && name.isNotEmpty ? name : groupId,
      isGroup: true,
      memberPeerIds: members,
      adminPeerIds: _normalizeMemberPeerIds(
        (meta['adminPeerIds'] as List? ?? const <dynamic>[])
            .whereType<String>()
            .toList(growable: false),
      ),
      delegationVersion: meta['delegationVersion'] as int? ?? 0,
      adminDelegations: (meta['adminDelegations'] is Map)
          ? (meta['adminDelegations'] as Map).map(
              (key, value) => MapEntry(
                key.toString(),
                Map<String, dynamic>.from(value as Map),
              ),
            )
          : <String, Map<String, dynamic>>{},
      ownerPeerId: (meta['ownerPeerId'] as String?)?.trim(),
      avatarPath: (meta['avatarPath'] as String?)?.trim(),
      avatarUpdatedAtMs: meta['avatarUpdatedAtMs'] as int? ?? 0,
      avatarRevision:
          meta['avatarRevision'] as int? ??
          (((meta['avatarPath'] as String?)?.trim().isNotEmpty == true)
              ? 1
              : 0),
      messagesLoaded: false,
    );
  }

  Future<void> rememberDeletedGroup(
    String groupId, {
    required String deletedByPeerId,
    Chat? chat,
  }) async {
    final nextMeta = Map<String, dynamic>.from(
      _groupMetaByGroupId[groupId] ?? const <String, dynamic>{},
    );
    nextMeta['isGroup'] = true;
    nextMeta['deletedAtMs'] = DateTime.now().millisecondsSinceEpoch;
    nextMeta['deletedByPeerId'] = deletedByPeerId;
    if (chat != null) {
      nextMeta['name'] = chat.name;
      nextMeta['ownerPeerId'] = chat.ownerPeerId;
      nextMeta['memberPeerIds'] = chat.memberPeerIds;
      nextMeta['adminPeerIds'] = chat.adminPeerIds;
      nextMeta['delegationVersion'] = chat.delegationVersion;
      nextMeta['adminDelegations'] = chat.adminDelegations.map(
        (peer, token) => MapEntry(peer, Map<String, dynamic>.from(token)),
      );
      nextMeta['avatarPath'] = chat.avatarPath;
      nextMeta['avatarUpdatedAtMs'] = chat.avatarUpdatedAtMs;
      nextMeta['avatarRevision'] = chat.avatarRevision;
    }
    await _commitGroupMeta(groupId, nextMeta);
  }

  Future<void> restoreDeletedGroup(String groupId) async {
    final current = _groupMetaByGroupId[groupId];
    if (current == null) {
      return;
    }
    final nextMeta = Map<String, dynamic>.from(current);
    final removedDeletedAt = nextMeta.remove('deletedAtMs') != null;
    final removedDeletedBy = nextMeta.remove('deletedByPeerId') != null;
    if (!removedDeletedAt && !removedDeletedBy) {
      return;
    }
    await _commitGroupMeta(groupId, nextMeta);
  }

  void applyGroupMeta(Chat chat) {
    final meta = _groupMetaByGroupId[chat.peerId];
    if (meta == null) {
      return;
    }
    final rawMembers = meta['memberPeerIds'];
    if (rawMembers is List) {
      final members =
          rawMembers
              .whereType<String>()
              .map((item) => item.trim())
              .where((item) => item.isNotEmpty)
              .toSet()
              .toList(growable: false)
            ..sort();
      if (members.isNotEmpty) {
        chat.memberPeerIds = members;
      }
    }
    final owner = (meta['ownerPeerId'] as String?)?.trim();
    if (owner != null && owner.isNotEmpty) {
      chat.ownerPeerId = owner;
    }
    final rawAdmins = meta['adminPeerIds'];
    if (rawAdmins is List) {
      chat.adminPeerIds = _normalizeMemberPeerIds(
        rawAdmins.whereType<String>().toList(growable: false),
      );
    }
    final rawDelegationVersion = meta['delegationVersion'];
    if (rawDelegationVersion is int &&
        rawDelegationVersion >= chat.delegationVersion) {
      chat.delegationVersion = rawDelegationVersion;
      final rawDelegations = meta['adminDelegations'];
      if (rawDelegations is Map) {
        chat.adminDelegations = rawDelegations.map(
          (key, value) =>
              MapEntry(key.toString(), Map<String, dynamic>.from(value as Map)),
        );
      }
    }
    final isGroup = meta['isGroup'] as bool?;
    if (isGroup == true) {
      chat.isGroup = true;
    }
    final groupName = (meta['name'] as String?)?.trim();
    if (groupName != null && groupName.isNotEmpty) {
      chat.name = groupName;
    }
    final avatarPath = (meta['avatarPath'] as String?)?.trim();
    if (avatarPath != null && avatarPath.isNotEmpty) {
      chat.avatarPath = avatarPath;
      chat.avatarUpdatedAtMs = meta['avatarUpdatedAtMs'] as int? ?? 0;
      chat.avatarRevision =
          meta['avatarRevision'] as int? ?? (avatarPath.isNotEmpty ? 1 : 0);
    }
  }

  /// Restores only this device's signed capability after the persisted group
  /// state has been merged. A stale summary can therefore not erase it.
  Future<void> restoreOwnDelegation(Chat chat) async {
    final localPeerId = localPeerIdProvider?.call().trim() ?? '';
    if (!chat.isGroup || localPeerId.isEmpty || chat.isOwner(localPeerId)) {
      return;
    }
    final raw = groupMetaBox.get(ownDelegationsStorageKey);
    final candidate = raw is Map ? raw[chat.peerId] : null;
    if (candidate is! Map ||
        !chat.memberPeerIds.contains(localPeerId) ||
        !chat.adminPeerIds.contains(localPeerId)) {
      if (candidate is Map) await _removeOwnDelegation(chat.peerId);
      return;
    }
    final token = Map<String, dynamic>.from(candidate);
    if (!await GroupAdminDelegationValidator.isUsable(
      token,
      groupId: chat.peerId,
      adminPeerId: localPeerId,
      delegationVersion: chat.delegationVersion,
    )) {
      await _removeOwnDelegation(chat.peerId);
      return;
    }
    chat.adminDelegations[localPeerId] = token;
  }

  Future<void> persistChatSummary(Chat chat) async {
    if ((chat.isGroup || Chat.isGroupLikePeerId(chat.peerId)) &&
        isGroupDeleted(chat.peerId)) {
      return;
    }
    final summaryJson = Map<String, dynamic>.from(chat.toJson())
      ..['messagesLoaded'] = false;
    await summaryStore.save(chat.peerId, summaryJson);
    if (chat.isGroup || Chat.isGroupLikePeerId(chat.peerId)) {
      final normalizedMembers = _normalizeMemberPeerIds(chat.memberPeerIds);
      if (!_sameMembers(chat.memberPeerIds, normalizedMembers)) {
        chat.memberPeerIds = normalizedMembers;
      }
      final normalizedAdmins = _normalizeMemberPeerIds(chat.adminPeerIds);
      if (!_sameMembers(chat.adminPeerIds, normalizedAdmins)) {
        chat.adminPeerIds = normalizedAdmins;
      }
      final nextMeta = <String, dynamic>{
        'isGroup': true,
        'name': chat.name,
        'ownerPeerId': chat.ownerPeerId,
        'memberPeerIds': normalizedMembers,
        'adminPeerIds': normalizedAdmins,
        'delegationVersion': chat.delegationVersion,
        'adminDelegations': chat.adminDelegations.map(
          (peer, token) => MapEntry(peer, Map<String, dynamic>.from(token)),
        ),
        'avatarPath': chat.avatarPath,
        'avatarUpdatedAtMs': chat.avatarUpdatedAtMs,
        'avatarRevision': chat.avatarRevision,
      };
      final currentMeta = _groupMetaByGroupId[chat.peerId];
      if (!_isSameGroupMeta(currentMeta, nextMeta)) {
        await _commitGroupMeta(chat.peerId, nextMeta);
      }
    } else if (_groupMetaByGroupId.containsKey(chat.peerId)) {
      await _commitGroupMeta(chat.peerId, null);
    }
    await _persistOwnDelegation(chat);
  }

  Future<void> _persistOwnDelegation(Chat chat) async {
    final localPeerId = localPeerIdProvider?.call().trim() ?? '';
    if (!chat.isGroup || localPeerId.isEmpty || chat.isOwner(localPeerId)) {
      return;
    }
    final raw = groupMetaBox.get(ownDelegationsStorageKey);
    final next = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    final token = chat.adminDelegations[localPeerId];
    final usable =
        chat.memberPeerIds.contains(localPeerId) &&
        chat.adminPeerIds.contains(localPeerId) &&
        await GroupAdminDelegationValidator.isUsable(
          token,
          groupId: chat.peerId,
          adminPeerId: localPeerId,
          delegationVersion: chat.delegationVersion,
        );
    if (usable) {
      next[chat.peerId] = Map<String, dynamic>.from(token!);
    } else {
      next.remove(chat.peerId);
    }
    await groupMetaBox.put(ownDelegationsStorageKey, next);
  }

  Future<void> _removeOwnDelegation(String groupId) async {
    final raw = groupMetaBox.get(ownDelegationsStorageKey);
    if (raw is! Map || !raw.containsKey(groupId)) return;
    final next = Map<String, dynamic>.from(raw)..remove(groupId);
    await groupMetaBox.put(ownDelegationsStorageKey, next);
  }

  List<String> _normalizeMemberPeerIds(List<String> members) {
    final normalized = members
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false);
    normalized.sort();
    return normalized;
  }

  bool _sameMembers(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  String? knownGroupOwnerPeerId(String groupId) {
    final metaOwner = (_groupMetaByGroupId[groupId]?['ownerPeerId'] as String?)
        ?.trim();
    if (metaOwner != null && metaOwner.isNotEmpty) {
      return metaOwner;
    }
    return null;
  }

  Future<void> removeGroupMeta(String peerId) async {
    if (_groupMetaByGroupId.containsKey(peerId)) {
      await _commitGroupMeta(peerId, null);
    }
  }

  bool _isSameGroupMeta(
    Map<String, dynamic>? current,
    Map<String, dynamic> next,
  ) {
    if (current == null) {
      return false;
    }
    final currentIsGroup = current['isGroup'] == true;
    final nextIsGroup = next['isGroup'] == true;
    if (currentIsGroup != nextIsGroup) {
      return false;
    }
    final currentName = (current['name'] as String?) ?? '';
    final nextName = (next['name'] as String?) ?? '';
    if (currentName != nextName) {
      return false;
    }
    final currentOwner = (current['ownerPeerId'] as String?) ?? '';
    final nextOwner = (next['ownerPeerId'] as String?) ?? '';
    if (currentOwner != nextOwner) {
      return false;
    }
    final currentMembers = ((current['memberPeerIds'] as List?) ?? const [])
        .whereType<String>()
        .toList(growable: false);
    final nextMembers = ((next['memberPeerIds'] as List?) ?? const [])
        .whereType<String>()
        .toList(growable: false);
    if (currentMembers.length != nextMembers.length) {
      return false;
    }
    for (var i = 0; i < currentMembers.length; i++) {
      if (currentMembers[i] != nextMembers[i]) {
        return false;
      }
    }
    final currentAdmins = ((current['adminPeerIds'] as List?) ?? const [])
        .whereType<String>()
        .toList(growable: false);
    final nextAdmins = ((next['adminPeerIds'] as List?) ?? const [])
        .whereType<String>()
        .toList(growable: false);
    if (!_sameMembers(currentAdmins, nextAdmins)) {
      return false;
    }
    final currentDelegationVersion = current['delegationVersion'] as int? ?? 0;
    final nextDelegationVersion = next['delegationVersion'] as int? ?? 0;
    if (currentDelegationVersion != nextDelegationVersion) {
      return false;
    }
    final currentDelegations = current['adminDelegations'];
    final nextDelegations = next['adminDelegations'];
    if ('$currentDelegations' != '$nextDelegations') {
      return false;
    }
    final currentAvatarPath = (current['avatarPath'] as String?) ?? '';
    final nextAvatarPath = (next['avatarPath'] as String?) ?? '';
    if (current['avatarUpdatedAtMs'] != next['avatarUpdatedAtMs'] ||
        currentAvatarPath != nextAvatarPath) {
      return false;
    }
    return true;
  }
}
