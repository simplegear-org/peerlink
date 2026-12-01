// SPDX-License-Identifier: MPL-2.0
import '../security/historical_group_key_recovery.dart';
import '../security/secret_state_box.dart';
import '../security/secret_store.dart';
import 'canonical_group_key_store.dart';
import 'dart:convert';

/// Called only under StorageService's exclusive canonical + secret writer leases.
/// Compatibility promotion is independent of chat/media migration version 2.
class GroupKeyPromotion {
  const GroupKeyPromotion(this.store, this.secrets, {this.onPhase});
  final CanonicalGroupKeyStore store;
  final SecretStore secrets;
  final void Function(String)? onPhase;
  static const legacyKeys = 'peerlink.group_keys.v1';
  static const legacyVersions = 'peerlink.group_key_versions.v1';
  static const aliases = [
    'peerlink.group_keys',
    legacyKeys,
    legacyVersions,
    HistoricalGroupKeyRecovery.storageKey,
  ];

  /// Read-only proof for explicit archive retirement, without reopening legacy
  /// promotion or mutating current keys/readiness/Keychain aliases.
  Future<bool> containsArchiveAggregate(String raw) async {
    final data = jsonDecode(raw);
    if (data is! Map || data.length > 1024) return false;
    final pairs = <String, (int, String)>{};
    final oldKeys = data[legacyKeys], oldVersions = data[legacyVersions];
    if (oldKeys == null && oldVersions != null) {
      return false;
    }
    if (oldKeys != null) {
      if (oldKeys is! Map || oldVersions != null && oldVersions is! Map) {
        return false;
      }
      if (oldVersions is Map &&
          oldVersions.keys.any((id) => !oldKeys.containsKey(id))) {
        return false;
      }
      for (final e in oldKeys.entries) {
        final v = (oldVersions as Map?)?[e.key] ?? 1;
        if (e.key is! String || v is! int || e.value is! String) return false;
        pairs[e.key as String] = (v, e.value as String);
      }
    }
    for (final e in data.entries) {
      if (e.key == legacyKeys || e.key == legacyVersions) continue;
      if (e.key is! String) return false;
      final name = e.key as String;
      if (name.startsWith(CanonicalGroupKeyStore.keyPrefix)) {
        final id = name.substring(CanonicalGroupKeyStore.keyPrefix.length);
        final v = data['${CanonicalGroupKeyStore.versionPrefix}$id'];
        if (v is! int || e.value is! String) return false;
        if (pairs.containsKey(id) && pairs[id] != (v, e.value as String)) {
          return false;
        }
        pairs[id] = (v, e.value as String);
      } else if (name.startsWith(CanonicalGroupKeyStore.versionPrefix)) {
        if (!data.containsKey(
          '${CanonicalGroupKeyStore.keyPrefix}${name.substring(CanonicalGroupKeyStore.versionPrefix.length)}',
        )) {
          return false;
        }
      } else {
        return false;
      }
    }
    for (final e in pairs.entries) {
      CanonicalGroupKeyStore.validate(e.key, e.value.$1, e.value.$2);
      if (await store.readVersion(e.key, e.value.$1) != e.value.$2) {
        return false;
      }
    }
    return true;
  }

  Future<void> run({
    required Map<String, dynamic> settings,
    required Future<void> Function() cleanSettings,
    List<String> additionalAggregates = const [],
    Future<void> Function()? revokeReadiness,
  }) async {
    await store.prepare();
    final sources = <String, String?>{};
    for (final alias in aliases) {
      sources[alias] = await secrets.read(alias);
    }
    if (additionalAggregates.isEmpty &&
        sources.values.every((value) => value == null) &&
        !settings.containsKey(legacyKeys) &&
        !settings.containsKey(legacyVersions) &&
        !settings.keys.any(
          (key) =>
              key.startsWith(CanonicalGroupKeyStore.keyPrefix) ||
              key.startsWith(CanonicalGroupKeyStore.versionPrefix),
        ) &&
        await store.isComplete()) {
      return;
    }
    // Compatibility admission is revoked before parsing any obsolete source.
    // A corrupt source must also block already-complete profile backgrounds.
    await revokeReadiness?.call();
    await store.checkpoint('pending');
    final records = <String, Map<int, String>>{};
    void add(String id, Object? version, Object? value) {
      final parsed = version is int ? version : int.tryParse('$version');
      if (parsed == null) throw StateError('Missing group key version');
      CanonicalGroupKeyStore.validate(id, parsed, value);
      final history = records.putIfAbsent(id, () => {});
      if (history[parsed] != null && history[parsed] != value) {
        throw StateError('Conflicting legacy group key version');
      }
      history[parsed] = value as String;
    }

    void legacy(Object? keys, Object? versions) {
      if (keys == null && versions == null) return;
      if (keys is! Map || (versions != null && versions is! Map)) {
        throw StateError('Invalid legacy group key maps');
      }
      final map = versions as Map? ?? {};
      for (final id in map.keys) {
        if (!keys.containsKey(id)) throw StateError('Orphan group key version');
      }
      for (final entry in keys.entries) {
        if (entry.key is! String) throw StateError('Invalid group identity');
        add(entry.key as String, map[entry.key] ?? 1, entry.value);
      }
    }

    void aggregate(String aggregate) {
      final data = decodeSecretState(aggregate);
      legacy(data[legacyKeys], data[legacyVersions]);
      for (final entry in data.entries) {
        if (entry.key == legacyKeys || entry.key == legacyVersions) continue;
        if (entry.key.startsWith(CanonicalGroupKeyStore.keyPrefix)) {
          final id = entry.key.substring(
            CanonicalGroupKeyStore.keyPrefix.length,
          );
          add(
            id,
            data['${CanonicalGroupKeyStore.versionPrefix}$id'],
            entry.value,
          );
        } else if (entry.key.startsWith(CanonicalGroupKeyStore.versionPrefix)) {
          final id = entry.key.substring(
            CanonicalGroupKeyStore.versionPrefix.length,
          );
          if (!data.containsKey('${CanonicalGroupKeyStore.keyPrefix}$id')) {
            throw StateError('Orphan group key version');
          }
        } else {
          throw StateError('Unknown legacy group key entry');
        }
      }
    }

    if (sources['peerlink.group_keys'] case final raw?) aggregate(raw);
    for (final raw in additionalAggregates) {
      aggregate(raw);
    }
    legacy(
      sources[legacyKeys] == null
          ? null
          : decodeSecretState(sources[legacyKeys]!),
      sources[legacyVersions] == null
          ? null
          : decodeSecretState(sources[legacyVersions]!),
    );
    legacy(settings[legacyKeys], settings[legacyVersions]);
    for (final entry in settings.entries) {
      if (entry.key.startsWith(CanonicalGroupKeyStore.keyPrefix)) {
        final id = entry.key.substring(CanonicalGroupKeyStore.keyPrefix.length);
        add(
          id,
          settings['${CanonicalGroupKeyStore.versionPrefix}$id'],
          entry.value,
        );
      } else if (entry.key.startsWith(CanonicalGroupKeyStore.versionPrefix)) {
        final id = entry.key.substring(
          CanonicalGroupKeyStore.versionPrefix.length,
        );
        if (!settings.containsKey('${CanonicalGroupKeyStore.keyPrefix}$id')) {
          throw StateError('Orphan settings group key version');
        }
      }
    }
    final archive = sources[HistoricalGroupKeyRecovery.storageKey];
    if (archive != null) {
      for (final group in decodeSecretState(archive).entries) {
        if (group.value is! Map) throw StateError('Invalid group recovery map');
        for (final entry in (group.value as Map).entries) {
          add(group.key, entry.key, entry.value);
        }
      }
    }
    onPhase?.call('group_keys_before_commit');
    await store.importRecords(records);
    onPhase?.call('group_keys_imported');
    // Independent committed reads prove every source pair before any removal.
    for (final group in records.entries) {
      for (final entry in group.value.entries) {
        if (await store.readVersion(group.key, entry.key) != entry.value) {
          throw StateError('Group key promotion equivalence failed');
        }
      }
    }
    for (final entry in sources.entries) {
      if (await secrets.read(entry.key) != entry.value) {
        throw StateError('Group key source changed during promotion');
      }
    }
    await cleanSettings();
    for (final entry in sources.entries) {
      if (entry.value != null) await secrets.delete(entry.key);
      if (await secrets.read(entry.key) != null) {
        throw StateError('Group key legacy cleanup failed');
      }
    }
    onPhase?.call('group_keys_cleaned');
    await store.checkpoint('complete');
    onPhase?.call('group_keys_complete');
  }
}
