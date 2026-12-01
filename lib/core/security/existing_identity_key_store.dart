// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'identity_service.dart';
import 'secret_store.dart';

/// Background identity observes an existing account/device projection, but
/// cannot mutate it or turn missing state into load-or-create admission.
class ExistingIdentityKeyStore implements IdentityKeyStore {
  const ExistingIdentityKeyStore(this.secrets);
  final SecretStore secrets;
  static const requiredKeys = {
    IdentityService.signingKeyStorageKey,
    IdentityService.agreementKeyStorageKey,
    IdentityService.installIdStorageKey,
    IdentityService.accountIdentityStorageKey,
    IdentityService.homeAccountIdentityStorageKey,
  };
  @override
  Future<String?> read(String key) async {
    if (!requiredKeys.contains(key)) {
      throw StateError('Unclassified identity item');
    }
    final value = await secrets.read(key);
    if (value == null || value.isEmpty) {
      throw StateError('Existing identity unavailable');
    }
    if (key == IdentityService.accountIdentityStorageKey ||
        key == IdentityService.homeAccountIdentityStorageKey) {
      final decoded = jsonDecode(value);
      if (decoded is! Map ||
          decoded['accountId'] is! String ||
          (decoded['accountId'] as String).isEmpty) {
        throw StateError('Existing account identity unavailable');
      }
    }
    return value;
  }

  @override
  Future<void> write(String key, String value) async {
    final existing = (await read(key))!;
    if (key == IdentityService.accountIdentityStorageKey ||
        key == IdentityService.homeAccountIdentityStorageKey) {
      if (jsonDecode(existing)['accountId'] != jsonDecode(value)['accountId']) {
        throw StateError('Background identity replacement forbidden');
      }
      // IdentityService recomputes current-device timestamps/cache during init.
      // This request-local projection must not overwrite concurrent foreground
      // account membership or endpoints. Root/identity items stay read-only.
    } else if (existing != value) {
      throw StateError('Background key replacement forbidden');
    }
  }

  @override
  Future<void> delete(String key) async =>
      throw StateError('Background identity deletion forbidden');
}
