// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import '../security/secret_store.dart';

/// One OS-resolved container and one kernel lease, held until every consumer is
/// disposed. Implementations must never accept roots/groups from push payloads.
abstract interface class SharedStorageAccess {
  Future<SharedStorageHandle> acquire({required bool requireReady});
}

abstract interface class SharedStorageHandle {
  Directory get root;
  SecretStore get secrets;
  bool get nativeReady;
  Future<void> verifyProtection();
  Future<void> release();
}
