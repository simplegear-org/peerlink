// SPDX-License-Identifier: MPL-2.0
import '../runtime/application_persistence.dart';
import 'secret_store.dart';
import 'existing_identity_key_store.dart';

/// Foreground compatibility promotion into an explicitly entitled instance of
/// the SAME platform SecretStore. Composition supplies the complete protected
/// item manifest (including session/peer trust aliases); never readAll/JSON keys.
/// Private aliases remain recovery evidence until independent NSE access proof
/// and release approval allow their retirement. This does not activate sharing.
class SharedSecretPromotion {
  static const profileKeys = {
    ...ExistingIdentityKeyStore.requiredKeys,
    'peerlink.database.key.v1',
    'peerlink.media.key.v1',
  };
  const SharedSecretPromotion({
    required this.source,
    required this.destination,
  });
  final SecretStore source;
  final SecretStore destination;

  Future<void> promote({
    required Set<String> requiredKeys,
    Set<String> optionalKeys = const {},
  }) => ApplicationPersistence.withMutationLock('shared_secrets', () async {
    final keys = {...requiredKeys, ...optionalKeys};
    if (keys.isEmpty ||
        keys.length > 4096 ||
        keys.any(
          (key) =>
              !key.startsWith('peerlink.') ||
              key.length > 2048 ||
              key.contains('group_key') ||
              key == 'peerlink.group_keys',
        )) {
      throw ArgumentError('Invalid protected item manifest');
    }
    // Preflight every source/destination before the first mutation. A platform
    // exception is never absence and must never trigger key generation/reset.
    final values = <String, String>{};
    for (final key in keys) {
      final original = await source.read(key);
      final shared = await destination.read(key);
      if (original == null) {
        if (requiredKeys.contains(key)) {
          throw StateError('Required protected item unavailable');
        }
        if (shared != null) throw StateError('Unowned shared protected item');
        continue;
      }
      if (original.isEmpty || shared != null && shared != original) {
        throw StateError('Conflicting protected items');
      }
      values[key] = original;
    }
    for (final entry in values.entries) {
      if (await destination.read(entry.key) == null) {
        await destination.write(entry.key, entry.value);
      }
      if (await destination.read(entry.key) != entry.value ||
          await source.read(entry.key) != entry.value) {
        throw StateError('Shared protected item verification failed');
      }
    }
  });
}
