// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'secret_store.dart';

/// Абстракция хранилища ключей identity.
abstract class IdentityKeyStore {
  /// Читает сохраненное значение по ключу.
  Future<String?> read(String key);

  /// Записывает значение по ключу.
  Future<void> write(String key, String value);

  /// Удаляет сохраненное значение по ключу.
  Future<void> delete(String key);
}

/// Platform-only secret storage. A platform error is never treated as absence.
class SecureIdentityKeyStore implements IdentityKeyStore {
  const SecureIdentityKeyStore({
    SecretStore secrets = const PlatformSecretStore(),
  }) : _secrets = secrets;

  final SecretStore _secrets;

  @override
  Future<String?> read(String key) => _secrets.read(key);

  @override
  Future<void> write(String key, String value) {
    return _secrets.write(key, value);
  }

  @override
  Future<void> delete(String key) => _secrets.delete(key);
}
