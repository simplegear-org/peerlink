// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';

import 'secret_state_box.dart';
import 'secret_store.dart';

/// Keychain-only quarantine for superseded group rotation pairs.
/// Not an authority for outgoing messages.
class HistoricalGroupKeyRecovery {
  const HistoricalGroupKeyRecovery(this.secrets);
  final SecretStore secrets;

  static const storageKey = 'peerlink.group_keys.recovery.v1';
  static const _keyPrefix = 'peerlink.group_key.v2.';
  static const _versionPrefix = 'peerlink.group_key_version.v2.';

  Future<bool> preserveOlderPairs(
    Map<String, dynamic> historical,
    Map<String, dynamic> current,
  ) async {
    final keys = <String>{};
    final versions = <String>{};
    for (final entry in historical.entries) {
      if (!current.containsKey(entry.key) ||
          jsonEncode(current[entry.key]) == jsonEncode(entry.value)) {
        continue;
      }
      if (entry.key.startsWith(_keyPrefix)) {
        keys.add(entry.key.substring(_keyPrefix.length));
      } else if (entry.key.startsWith(_versionPrefix)) {
        versions.add(entry.key.substring(_versionPrefix.length));
      } else {
        return false;
      }
    }
    if (keys.isEmpty ||
        keys.contains('') ||
        keys.length != versions.length ||
        !keys.containsAll(versions)) {
      return false;
    }
    for (final group in keys) {
      final oldVersion = historical['$_versionPrefix$group'];
      final newVersion = current['$_versionPrefix$group'];
      if (oldVersion is! int ||
          newVersion is! int ||
          oldVersion <= 0 ||
          newVersion <= oldVersion ||
          !_validKey(historical['$_keyPrefix$group']) ||
          !_validKey(current['$_keyPrefix$group'])) {
        return false;
      }
    }
    final previous = await secrets.read(storageKey);
    final archive = previous == null
        ? <String, dynamic>{}
        : decodeSecretState(previous);
    for (final group in keys) {
      final version = historical['$_versionPrefix$group'] as int;
      final key = historical['$_keyPrefix$group'] as String;
      final existing = archive[group];
      if (existing != null && existing is! Map) {
        throw StateError('Group recovery archive structure conflict');
      }
      final entries = existing == null
          ? <String, dynamic>{}
          : Map<String, dynamic>.from(existing as Map);
      if (entries.containsKey('$version') && entries['$version'] != key) {
        throw StateError('Group recovery archive entry conflict');
      }
      entries['$version'] = key;
      archive[group] = entries;
    }
    final target = jsonEncode(archive);
    if (previous != target) await secrets.write(storageKey, target);
    final readBack = await secrets.read(storageKey);
    if (readBack == null || jsonEncode(decodeSecretState(readBack)) != target) {
      throw StateError('Group recovery archive read-back failed');
    }
    return true;
  }

  static bool _validKey(Object? value) {
    if (value is! String) return false;
    try {
      return base64Decode(value).length == 32;
    } on FormatException {
      return false;
    }
  }
}
