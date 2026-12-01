// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:peerlink/core/runtime/storage_service.dart';

/// Local durable avatar recovery. This component has no transport dependency.
class LocalAvatarCache {
  LocalAvatarCache({required StorageService storage}) : _storage = storage;

  static const settingsKey = 'peer_avatars_v1';
  static const maxAvatarBytes = 1024 * 1024;
  final StorageService _storage;

  Iterable<String> get peerIds {
    final raw = _storage.getSettings().get(settingsKey);
    return raw is Map
        ? raw.keys
              .map((key) => key.toString().trim())
              .where((id) => id.isNotEmpty)
        : const <String>[];
  }

  String? validPathForPeer(String peerId) {
    final record = _recordFor(peerId);
    final path = _storage.mediaPaths.resolve(
      record?['path']?.toString().trim(),
    );
    if (path == null || path.isEmpty || !File(path).existsSync()) {
      return null;
    }
    return path;
  }

  Future<String?> restorePathForPeer(String peerId) async {
    final normalizedPeerId = peerId.trim();
    if (normalizedPeerId.isEmpty) return null;
    final existing = validPathForPeer(normalizedPeerId);
    if (existing != null) return existing;

    final record = _recordFor(normalizedPeerId);
    final encoded = record?['embeddedBytesBase64']?.toString().trim();
    if (encoded == null || encoded.isEmpty) return null;
    final bytes = _decodeEmbeddedBytes(encoded);
    if (bytes == null) return null;
    final updatedAtMs = int.tryParse('${record?['updatedAtMs'] ?? 0}') ?? 0;
    final mimeType = record?['mimeType']?.toString().trim();
    final restoredPath = await _storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: '${normalizedPeerId}_$updatedAtMs',
      fileName: 'avatar_$normalizedPeerId.${_safeMimeExt(mimeType)}',
      bytes: bytes,
    );
    if (restoredPath.isEmpty) return null;
    await _storage.getSettings().update(settingsKey, (current) {
      final avatars = current is Map
          ? Map<String, dynamic>.from(current)
          : <String, dynamic>{};
      final latest = avatars[normalizedPeerId];
      if (latest is! Map ||
          latest['updatedAtMs'] != record?['updatedAtMs'] ||
          latest['path'] != record?['path'] ||
          latest['embeddedBytesBase64'] != record?['embeddedBytesBase64']) {
        return avatars;
      }
      final next = Map<String, dynamic>.from(latest)
        ..['path'] = _storage.mediaPaths.encode(restoredPath)
        ..remove('embeddedBytesBase64');
      avatars[normalizedPeerId] = next;
      return avatars;
    });
    return validPathForPeer(normalizedPeerId);
  }

  Map<String, dynamic>? _recordFor(String peerId) {
    final raw = _storage.getSettings().get(settingsKey);
    if (raw is! Map) return null;
    final record = raw[peerId];
    return record is Map ? Map<String, dynamic>.from(record) : null;
  }

  Uint8List? _decodeEmbeddedBytes(String encoded) {
    try {
      final bytes = base64Decode(encoded);
      return bytes.isEmpty || bytes.length > maxAvatarBytes ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  String _safeMimeExt(String? mimeType) {
    final normalized = mimeType?.toLowerCase() ?? '';
    if (normalized.contains('png')) return 'png';
    if (normalized.contains('jpeg') || normalized.contains('jpg')) return 'jpg';
    if (normalized.contains('webp')) return 'webp';
    return 'img';
  }
}
