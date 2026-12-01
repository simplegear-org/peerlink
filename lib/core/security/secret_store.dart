// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../runtime/secure_storage_platform_options.dart';

/// Security secrets only. Absence is null; platform failure must propagate.
abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// No filesystem dependency, fallback, probe, cache or error-triggered reset.
class PlatformSecretStore implements SecretStore {
  const PlatformSecretStore({
    FlutterSecureStorage storage = peerLinkSecureStorage,
  }) : _storage = storage;

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) async {
    final value = await _storage.read(key: key);
    if (value != null && value.isEmpty) {
      throw StateError('Empty platform secret');
    }
    return value;
  }

  @override
  Future<void> write(String key, String value) async {
    if (value.isEmpty) throw ArgumentError('Empty platform secret');
    await _storage.write(key: key, value: value);
  }

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}
