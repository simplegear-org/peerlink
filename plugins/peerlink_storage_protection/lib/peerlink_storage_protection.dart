// SPDX-License-Identifier: MPL-2.0
import 'package:flutter/services.dart';

/// Registered per engine, including headless engines; has no Activity owner.
class PeerlinkStorageProtection {
  const PeerlinkStorageProtection();
  static const _channel = MethodChannel(
    'org.simplegear.peerlink/storage_protection',
  );

  Future<void> prepare({
    required String path,
    required bool create,
    required bool requireExisting,
    bool temporary = false,
    bool verifyOnly = false,
    bool migrateNativeProjections = false,
  }) async {
    final result = await _channel
        .invokeMethod<bool>('prepare', {
          'path': path,
          'create': create,
          'requireExisting': requireExisting,
          'temporary': temporary,
          'verifyOnly': verifyOnly,
          'migrateNativeProjections': migrateNativeProjections,
        })
        .timeout(const Duration(seconds: 15));
    if (result != true) {
      throw StateError('Storage protection was not confirmed');
    }
  }
}
