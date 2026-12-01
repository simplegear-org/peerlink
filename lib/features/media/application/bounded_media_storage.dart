// SPDX-License-Identifier: MPL-2.0
import 'dart:typed_data';
import 'local_media_access.dart';

/// Narrow capability on the existing canonical owner, passed by composition.
abstract interface class BoundedMediaStorage {
  Future<LocalMediaLease> createEncryptedDownload();
  Future<Uint8List> readEncryptedDownload(String path, int maxBytes);
  Future<String?> recoverAuthenticatedMedia(
    String peerId,
    String messageId,
    int expectedSize,
  );
  Future<String> saveAuthenticatedBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List bytes,
  });
}
