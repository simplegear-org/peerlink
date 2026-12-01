// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:peerlink_storage_protection/peerlink_storage_protection.dart';

/// Native lifecycle gate, reused before migration and after root relocation.
class StorageFilesystemProtection {
  const StorageFilesystemProtection._();

  static Future<void> prepareCanonical(
    Directory root, {
    required bool foreground,
  }) async {
    if (!Platform.isIOS && !Platform.isAndroid) return;
    await const PeerlinkStorageProtection().prepare(
      path: root.path,
      create: false,
      requireExisting: !foreground,
      migrateNativeProjections: foreground && Platform.isAndroid,
    );
  }

  static Future<void> prepareTemporary(Directory base) async {
    if (!Platform.isIOS) return;
    await const PeerlinkStorageProtection().prepare(
      path: base.path,
      create: true,
      requireExisting: true,
      temporary: true,
    );
  }
}
