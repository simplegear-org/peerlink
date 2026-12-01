// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';
import 'historical_group_key_recovery.dart';
import 'secret_store.dart';
import 'secret_state_box.dart';

/// Foreground upgrade only; never a runtime fallback for secret owners.
class LegacySecretMigration {
  const LegacySecretMigration({required this.directory, required this.secrets});
  final Directory directory;
  final SecretStore secrets;

  static bool isSecretKey(String key) =>
      key.startsWith('peerlink.identity.') ||
      key.startsWith('peerlink.peer_identity.v1.') ||
      key == 'peerlink.account.identity.v1' ||
      key == 'peerlink.account.identity.home.v1' ||
      key == 'peerlink.database.key' ||
      key == 'peerlink.media.key' ||
      key == 'peerlink.group_keys';

  Future<void> run({
    required bool foreground,
    bool deferCleanup = false,
    bool skipGroupKeys = false,
    bool Function(String, String)? alreadyPromoted,
    void Function(String, String, String)? markPromoted,
  }) async {
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      final name = entity.uri.pathSegments.last;
      final key = name.substring(0, name.length - 5);
      if (!isSecretKey(key)) continue;
      if (skipGroupKeys && key == 'peerlink.group_keys') continue;
      if (!foreground) {
        throw StateError('Secret migration requires foreground startup');
      }
      final source = await entity.readAsString();
      if (source.isEmpty) throw StateError('Empty legacy secret');
      if (key == 'peerlink.group_keys') {
        decodeSecretState(source);
      }
      final existing = await secrets.read(key);
      if (alreadyPromoted?.call(entity.path, key) == true) {
        if (existing == null || existing.isEmpty) {
          throw StateError('Promoted secret is unavailable');
        }
        continue;
      }
      final securityMetadata =
          key.startsWith('peerlink.peer_identity.v1.') ||
          key == 'peerlink.account.identity.v1' ||
          key == 'peerlink.account.identity.home.v1';
      // Mutable group boxes historically preferred the file over the platform
      // copy. Security metadata used platform-first reads, so stale metadata
      // files must not overwrite its current authority. Private-key/installation
      // conflicts require explicit recovery rather than guessing.
      if (existing != null &&
          existing != source &&
          !securityMetadata &&
          key != 'peerlink.group_keys') {
        throw StateError('Conflicting legacy secret copies');
      }
      var target = securityMetadata && existing != null ? existing : source;
      if (key == 'peerlink.group_keys' &&
          existing != null &&
          existing != source) {
        final fileState = decodeSecretState(source);
        final platformState = decodeSecretState(existing);
        final conflict = fileState.entries.any(
          (entry) =>
              platformState.containsKey(entry.key) &&
              jsonEncode(platformState[entry.key]) != jsonEncode(entry.value),
        );
        var preferPlatform = false;
        if (conflict) {
          final recovery = HistoricalGroupKeyRecovery(secrets);
          if (await recovery.preserveOlderPairs(fileState, platformState)) {
            preferPlatform = true;
          } else if (!await recovery.preserveOlderPairs(
            platformState,
            fileState,
          )) {
            throw StateError('Conflicting legacy group secret copies');
          }
        }
        target = jsonEncode(
          preferPlatform
              ? {...fileState, ...platformState}
              : {...platformState, ...fileState},
        );
      }
      if (existing != target) await secrets.write(key, target);
      if (await secrets.read(key) != target) {
        throw StateError('Legacy secret promotion validation failed');
      }
      markPromoted?.call(entity.path, key, target);
      if (!deferCleanup) await entity.delete();
    }
  }
}
