// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'secret_state_box.dart';
import 'group_key_delivery.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

class GroupKeyVersionException implements Exception, DiagnosticFailure {
  const GroupKeyVersionException();
  @override
  DiagnosticReason get diagnosticReason =>
      DiagnosticReason.invalidConfiguration;
}

abstract class GroupKeyStore {
  Iterable<String> get keys;
  dynamic get(String key);
  Future<void> put(String key, dynamic value);
  Future<void> putAll(Map<String, dynamic> values);
  Future<void> delete(String key);
}

abstract interface class AtomicGroupKeyStore {
  Future<void> compareAndPutAll(
    Map<String, dynamic> expected,
    Map<String, dynamic> values,
  );
}

abstract interface class HistoricalGroupKeyStore {
  Future<({String keyBase64, int version})?> readCurrent(String groupId);
  Future<String?> readVersion(String groupId, int version);
  Future<List<String>> readCandidates(String groupId);
}

class PlatformGroupKeyStore
    implements
        GroupKeyStore,
        AtomicGroupKeyStore,
        HistoricalGroupKeyStore,
        GroupKeyDeliveryProvider {
  final SecretStateBox _box;

  PlatformGroupKeyStore(this._box);

  @override
  GroupKeyDeliveryStore? get deliveryStore {
    final provider = _box;
    return provider is GroupKeyDeliveryProvider
        ? (provider as GroupKeyDeliveryProvider).deliveryStore
        : null;
  }

  @override
  Iterable<String> get keys => _box.keys;

  @override
  dynamic get(String key) => _box.get(key);

  @override
  Future<void> put(String key, dynamic value) => _box.put(key, value);

  @override
  Future<void> putAll(Map<String, dynamic> values) => _box.putAll(values);

  @override
  Future<void> compareAndPutAll(
    Map<String, dynamic> expected,
    Map<String, dynamic> values,
  ) {
    final box = _box;
    if (box is! AtomicSecretStateBox) {
      throw StateError('Atomic group state unavailable');
    }
    return (box as AtomicSecretStateBox).compareAndPutAll(expected, values);
  }

  @override
  Future<void> delete(String key) => _box.delete(key);

  @override
  Future<({String keyBase64, int version})?> readCurrent(String groupId) async {
    final box = _box;
    if (box is HistoricalSecretStateBox) {
      return (box as HistoricalSecretStateBox).readCurrent(groupId);
    }
    final key = get('peerlink.group_key.v2.$groupId');
    final version = get('peerlink.group_key_version.v2.$groupId');
    return key is String && version is int
        ? (keyBase64: key, version: version)
        : null;
  }

  @override
  Future<String?> readVersion(String groupId, int version) async {
    final box = _box;
    if (box is HistoricalSecretStateBox) {
      return (box as HistoricalSecretStateBox).readVersion(groupId, version);
    }
    return null;
  }

  @override
  Future<List<String>> readCandidates(String groupId) async {
    final box = _box;
    if (box is HistoricalSecretStateBox) {
      return (box as HistoricalSecretStateBox).readCandidates(groupId);
    }
    final key = get('peerlink.group_key.v2.$groupId');
    return key is String ? [key] : [];
  }
}

class GroupKeyRotationResult {
  final String keyBase64;
  final int version;

  const GroupKeyRotationResult({
    required this.keyBase64,
    required this.version,
  });
}

class GroupKeyGcReport {
  final int removedKeys;
  final int removedVersions;

  const GroupKeyGcReport({
    required this.removedKeys,
    required this.removedVersions,
  });
}

class GroupKeyService {
  static const maxSafeKeyVersion = 9007199254740991;
  static const String legacyGroupKeysStorageKey = 'peerlink.group_keys.v1';
  static const String legacyGroupKeyVersionsStorageKey =
      'peerlink.group_key_versions.v1';

  static const String _groupKeyStoragePrefix = 'peerlink.group_key.v2.';
  static const String _groupKeyVersionStoragePrefix =
      'peerlink.group_key_version.v2.';

  final GroupKeyStore _store;
  final Map<String, String> _groupKeyByGroupId = <String, String>{};
  final Map<String, int> _groupKeyVersionByGroupId = <String, int>{};

  GroupKeyService(GroupKeyStore store) : _store = store;

  GroupKeyDeliveryStore? get deliveryStore {
    final provider = _store;
    return provider is GroupKeyDeliveryProvider
        ? (provider as GroupKeyDeliveryProvider).deliveryStore
        : null;
  }

  factory GroupKeyService.forSecretStateBox(SecretStateBox secrets) {
    return GroupKeyService(PlatformGroupKeyStore(secrets));
  }

  Future<void> initialize() async {
    _loadFromPerGroupStorage();
    await _migrateLegacyStorageIfNeeded();
  }

  /// Request-local existing-only projection. Never enumerates keys or migrates
  /// legacy state. The caller owns this service until the request is idle.
  void loadGroup(String groupId) {
    _groupKeyByGroupId.clear();
    _groupKeyVersionByGroupId.clear();
    final key = _store.get(_groupKeyStorageKey(groupId));
    final version = _parsePositiveInt(
      _store.get(_groupVersionStorageKey(groupId)),
    );
    if (key == null && version == null) return;
    if (key is! String ||
        key.length != 44 ||
        !_isValidGroupKeyBase64(key) ||
        version == null) {
      throw StateError('Group state requires foreground recovery');
    }
    _groupKeyByGroupId[groupId] = key;
    _groupKeyVersionByGroupId[groupId] = version;
  }

  String? keyForGroup(String groupId) {
    return _groupKeyByGroupId[groupId];
  }

  int keyVersionForGroup(String groupId) {
    return _groupKeyVersionByGroupId[groupId] ?? 0;
  }

  Future<String?> loadKey(String groupId, int version) async {
    final store = _store;
    if (store is HistoricalGroupKeyStore) {
      return (store as HistoricalGroupKeyStore).readVersion(groupId, version);
    }
    return keyVersionForGroup(groupId) == version ? keyForGroup(groupId) : null;
  }

  Future<String?> loadCurrentKey(String groupId) async {
    return (await loadCurrentKeyPair(groupId))?.keyBase64;
  }

  /// Capture key and version from one durable read. Callers distributing a key
  /// must not combine its bytes with a subsequently changed cached version.
  Future<({String keyBase64, int version})?> loadCurrentKeyPair(
    String groupId,
  ) async {
    final store = _store;
    if (store is HistoricalGroupKeyStore) {
      final current = await (store as HistoricalGroupKeyStore).readCurrent(
        groupId,
      );
      if (current == null) {
        _groupKeyByGroupId.remove(groupId);
        _groupKeyVersionByGroupId.remove(groupId);
        return null;
      }
      _groupKeyByGroupId[groupId] = current.keyBase64;
      _groupKeyVersionByGroupId[groupId] = current.version;
      return current;
    }
    final key = keyForGroup(groupId);
    return key == null
        ? null
        : (keyBase64: key, version: keyVersionForGroup(groupId));
  }

  Future<List<String>> decryptionCandidates(String groupId) async {
    final store = _store;
    if (store is HistoricalGroupKeyStore) {
      return (store as HistoricalGroupKeyStore).readCandidates(groupId);
    }
    final key = keyForGroup(groupId);
    return key == null ? [] : [key];
  }

  Future<void> _commitPair(String groupId, String key, int version) async {
    final values = {
      _groupKeyStorageKey(groupId): key,
      _groupVersionStorageKey(groupId): version,
    };
    final store = _store;
    if (store is AtomicGroupKeyStore) {
      await (store as AtomicGroupKeyStore).compareAndPutAll({
        _groupKeyStorageKey(groupId): keyForGroup(groupId),
        _groupVersionStorageKey(groupId): keyVersionForGroup(groupId) == 0
            ? null
            : keyVersionForGroup(groupId),
      }, values);
    } else {
      await store.putAll(values);
    }
  }

  Future<String> ensureGroupKey(String groupId) async {
    final normalizedGroupId = groupId.trim();
    if (normalizedGroupId.isEmpty) {
      throw ArgumentError('groupId must not be empty');
    }
    final existing = await loadCurrentKey(normalizedGroupId);
    if (existing != null && existing.isNotEmpty) {
      if ((_groupKeyVersionByGroupId[normalizedGroupId] ?? 0) <= 0) {
        await _writeGroupVersion(normalizedGroupId, 1);
        _groupKeyVersionByGroupId[normalizedGroupId] = 1;
      }
      return existing;
    }

    final keyBase64 = _generateGroupKeyBase64();
    await _commitPair(normalizedGroupId, keyBase64, 1);
    _groupKeyByGroupId[normalizedGroupId] = keyBase64;
    _groupKeyVersionByGroupId[normalizedGroupId] = 1;
    return keyBase64;
  }

  Future<GroupKeyRotationResult> rotateGroupKey(
    String groupId, {
    int? minimumVersion,
    String? issuer,
    Set<String>? members,
    bool requirePending = false,
    GroupKeyAuthority? authority,
    bool creating = false,
  }) async {
    final normalizedGroupId = groupId.trim();
    if (normalizedGroupId.isEmpty) {
      throw ArgumentError('groupId must not be empty');
    }
    final prior = await loadCurrentKeyPair(normalizedGroupId);
    final nextVersion = max((prior?.version ?? 0) + 1, minimumVersion ?? 1);
    if ((minimumVersion != null && minimumVersion < 1) ||
        nextVersion > maxSafeKeyVersion) {
      throw const GroupKeyVersionException();
    }
    final nextKey = _generateGroupKeyBase64();
    final ledger = deliveryStore;
    if (ledger != null && issuer != null && members != null) {
      await AppFileLogger.context.trace(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.persist,
        () => ledger.commitRotation(
          normalizedGroupId,
          prior?.version,
          prior?.keyBase64,
          nextVersion,
          nextKey,
          issuer,
          members,
          requirePending: requirePending,
          authority: authority,
          creating: creating,
        ),
        checkpoint: DiagnosticCheckpoint.groupKeyEpochGrant,
      );
    } else {
      await _commitPair(normalizedGroupId, nextKey, nextVersion);
    }
    _groupKeyByGroupId[normalizedGroupId] = nextKey;
    _groupKeyVersionByGroupId[normalizedGroupId] = nextVersion;
    return GroupKeyRotationResult(keyBase64: nextKey, version: nextVersion);
  }

  Future<bool> applyIncomingGroupKey({
    required String groupId,
    required String groupKeyBase64,
    required int keyVersion,
    bool requireCompareAndSet = false,
  }) async {
    var outcomeReason = DiagnosticReason.invalidEnvelope;
    return AppFileLogger.context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.persist,
      () async {
        final normalizedGroupId = groupId.trim();
        final normalizedKey = groupKeyBase64.trim();
        if (normalizedGroupId.isEmpty ||
            keyVersion <= 0 ||
            keyVersion > maxSafeKeyVersion ||
            !_isValidGroupKeyBase64(normalizedKey)) {
          return false;
        }

        final incomingVersion = keyVersion <= 0 ? 1 : keyVersion;
        // Foreground can outlive an independent headless writer. Bounded CAS keeps
        // the snapshot admitted immediately before dispatch; foreground refreshes.
        if (!requireCompareAndSet) await loadCurrentKey(normalizedGroupId);
        final currentVersion =
            _groupKeyVersionByGroupId[normalizedGroupId] ?? 0;
        final currentKey = _groupKeyByGroupId[normalizedGroupId];
        final historical = await loadKey(normalizedGroupId, incomingVersion);
        if ((historical != null && historical != normalizedKey) ||
            (incomingVersion == currentVersion &&
                currentKey != normalizedKey)) {
          throw StateError('Conflicting group key version');
        }
        if (incomingVersion < currentVersion) {
          // An authorized recovery response may fill a missing historical version;
          // the canonical writer never lowers current. Legacy stores cannot do so.
          if (_store is HistoricalGroupKeyStore && historical == null) {
            final values = {
              _groupKeyStorageKey(normalizedGroupId): normalizedKey,
              _groupVersionStorageKey(normalizedGroupId): incomingVersion,
            };
            if (requireCompareAndSet) {
              final store = _store;
              if (store is! AtomicGroupKeyStore) {
                throw StateError('Bounded group key update unavailable');
              }
              await (store as AtomicGroupKeyStore).compareAndPutAll({
                _groupKeyStorageKey(normalizedGroupId): currentKey,
                _groupVersionStorageKey(normalizedGroupId): currentVersion,
              }, values);
            } else {
              await _store.putAll(values);
            }
            outcomeReason = DiagnosticReason.groupKeyHistoricalImported;
            return true;
          }
          outcomeReason = DiagnosticReason.groupKeyHistoricalRetained;
          return false;
        }
        if (!requireCompareAndSet &&
            incomingVersion == currentVersion &&
            currentKey == normalizedKey) {
          outcomeReason = DiagnosticReason.groupKeyAlreadyCurrent;
          return false;
        }

        final values = {
          _groupKeyStorageKey(normalizedGroupId): normalizedKey,
          _groupVersionStorageKey(normalizedGroupId): incomingVersion,
        };
        if (requireCompareAndSet) {
          final store = _store;
          if (store is! AtomicGroupKeyStore ||
              (incomingVersion == currentVersion &&
                  currentKey != normalizedKey)) {
            throw StateError('Bounded group key update unavailable');
          }
          await (store as AtomicGroupKeyStore).compareAndPutAll({
            _groupKeyStorageKey(normalizedGroupId): currentKey,
            _groupVersionStorageKey(normalizedGroupId): currentVersion == 0
                ? null
                : currentVersion,
          }, values);
        } else {
          await _commitPair(normalizedGroupId, normalizedKey, incomingVersion);
        }
        _groupKeyByGroupId[normalizedGroupId] = normalizedKey;
        _groupKeyVersionByGroupId[normalizedGroupId] = incomingVersion;
        outcomeReason = DiagnosticReason.none;
        return true;
      },
      checkpoint: DiagnosticCheckpoint.groupKeyControl,
      outcome: (changed) =>
          changed ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (_) => outcomeReason,
    );
  }

  Future<void> deleteGroupKeys(String groupId) async {
    final normalizedGroupId = groupId.trim();
    if (normalizedGroupId.isEmpty) {
      return;
    }
    await _store.delete(_groupKeyStorageKey(normalizedGroupId));
    await _store.delete(_groupVersionStorageKey(normalizedGroupId));
    _groupKeyByGroupId.remove(normalizedGroupId);
    _groupKeyVersionByGroupId.remove(normalizedGroupId);
  }

  Future<GroupKeyGcReport> runGc({required Set<String> activeGroupIds}) async {
    final normalizedActive = activeGroupIds
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet();

    var removedKeys = 0;
    var removedVersions = 0;

    final storedGroupIds = <String>{
      ..._groupKeyByGroupId.keys,
      ..._groupKeyVersionByGroupId.keys,
    };

    for (final groupId in storedGroupIds) {
      if (normalizedActive.contains(groupId)) {
        continue;
      }

      if (_groupKeyByGroupId.containsKey(groupId)) {
        await _store.delete(_groupKeyStorageKey(groupId));
        _groupKeyByGroupId.remove(groupId);
        removedKeys += 1;
      }
      if (_groupKeyVersionByGroupId.containsKey(groupId)) {
        await _store.delete(_groupVersionStorageKey(groupId));
        _groupKeyVersionByGroupId.remove(groupId);
        removedVersions += 1;
      }
    }

    return GroupKeyGcReport(
      removedKeys: removedKeys,
      removedVersions: removedVersions,
    );
  }

  void _loadFromPerGroupStorage() {
    _groupKeyByGroupId.clear();
    _groupKeyVersionByGroupId.clear();

    for (final rawKey in _store.keys) {
      final storageKey = rawKey.trim();
      if (storageKey.isEmpty) {
        continue;
      }

      if (storageKey.startsWith(_groupKeyStoragePrefix)) {
        final groupId = storageKey.substring(_groupKeyStoragePrefix.length);
        if (groupId.isEmpty) {
          continue;
        }
        final rawValue = _store.get(storageKey);
        if (rawValue is! String || !_isValidGroupKeyBase64(rawValue)) {
          throw const FormatException('Invalid persisted group key');
        }
        _groupKeyByGroupId[groupId] = rawValue;
        continue;
      }

      if (storageKey.startsWith(_groupKeyVersionStoragePrefix)) {
        final groupId = storageKey.substring(
          _groupKeyVersionStoragePrefix.length,
        );
        if (groupId.isEmpty) {
          continue;
        }
        final rawValue = _store.get(storageKey);
        final parsed = _parsePositiveInt(rawValue);
        if (parsed != null) {
          _groupKeyVersionByGroupId[groupId] = parsed;
        }
      }
    }
  }

  Future<void> _migrateLegacyStorageIfNeeded() async {
    final legacyKeysRaw = _store.get(legacyGroupKeysStorageKey);
    final legacyVersionsRaw = _store.get(legacyGroupKeyVersionsStorageKey);

    var migratedSomething = false;

    if (legacyKeysRaw is Map) {
      for (final entry in legacyKeysRaw.entries) {
        if (entry.key is! String || entry.value is! String) {
          continue;
        }
        final groupId = (entry.key as String).trim();
        final keyBase64 = (entry.value as String).trim();
        if (groupId.isEmpty || !_isValidGroupKeyBase64(keyBase64)) {
          continue;
        }
        if (_groupKeyByGroupId.containsKey(groupId)) {
          continue;
        }
        await _writeGroupKey(groupId, keyBase64);
        _groupKeyByGroupId[groupId] = keyBase64;
        migratedSomething = true;
      }
    }

    if (legacyVersionsRaw is Map) {
      for (final entry in legacyVersionsRaw.entries) {
        if (entry.key is! String) {
          continue;
        }
        final groupId = (entry.key as String).trim();
        if (groupId.isEmpty) {
          continue;
        }
        final parsed = _parsePositiveInt(entry.value);
        if (parsed == null) {
          continue;
        }
        if ((_groupKeyVersionByGroupId[groupId] ?? 0) >= parsed) {
          continue;
        }
        await _writeGroupVersion(groupId, parsed);
        _groupKeyVersionByGroupId[groupId] = parsed;
        migratedSomething = true;
      }
    }

    // Ensure default version for migrated keys without explicit version.
    for (final groupId in _groupKeyByGroupId.keys) {
      if ((_groupKeyVersionByGroupId[groupId] ?? 0) > 0) {
        continue;
      }
      await _writeGroupVersion(groupId, 1);
      _groupKeyVersionByGroupId[groupId] = 1;
      migratedSomething = true;
    }

    if (migratedSomething ||
        legacyKeysRaw != null ||
        legacyVersionsRaw != null) {
      await _store.delete(legacyGroupKeysStorageKey);
      await _store.delete(legacyGroupKeyVersionsStorageKey);
    }
  }

  Future<void> _writeGroupKey(String groupId, String keyBase64) async {
    await _store.put(_groupKeyStorageKey(groupId), keyBase64);
  }

  Future<void> _writeGroupVersion(String groupId, int version) async {
    await _store.put(_groupVersionStorageKey(groupId), version);
  }

  static String _groupKeyStorageKey(String groupId) {
    return '$_groupKeyStoragePrefix$groupId';
  }

  static String _groupVersionStorageKey(String groupId) {
    return '$_groupKeyVersionStoragePrefix$groupId';
  }

  static int? _parsePositiveInt(dynamic value) {
    if (value is int) {
      return value > 0 ? value : null;
    }
    if (value is String) {
      final parsed = int.tryParse(value);
      if (parsed != null && parsed > 0) {
        return parsed;
      }
    }
    return null;
  }

  static bool _isValidGroupKeyBase64(String value) {
    try {
      final decoded = base64Decode(value);
      return decoded.length == 32 && base64Encode(decoded) == value;
    } catch (_) {
      return false;
    }
  }

  static String _generateGroupKeyBase64() {
    final random = Random.secure();
    final key = Uint8List(32);
    for (var i = 0; i < key.length; i++) {
      key[i] = random.nextInt(256);
    }
    return base64Encode(key);
  }
}
