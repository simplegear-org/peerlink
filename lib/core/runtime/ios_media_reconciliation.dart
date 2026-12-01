// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';

import 'media_path_codec.dart';

/// One-shot iOS recovery for media bytes that survived in any historical
/// PeerLink storage root.
///
/// Runs before StorageService opens SQLite. Sources and migration backups are
/// read-only; recovered files are copied into the durable canonical media root.
class IosMediaReconciliation {
  const IosMediaReconciliation._();

  static const marker = '.ios-media-reconciliation-v1';

  static Future<Directory> reconcile({
    required Directory canonicalRoot,
    required List<Directory> sourceRoots,
    Directory? pickedImagesRoot,
  }) {
    return Isolate.run(
      () => _reconcileSync(canonicalRoot, sourceRoots, pickedImagesRoot),
    );
  }

  static Directory _reconcileSync(
    Directory canonicalRoot,
    List<Directory> sourceRoots,
    Directory? pickedImagesRoot,
  ) {
    canonicalRoot.createSync(recursive: true);
    final markerFile = File('${canonicalRoot.path}/$marker');
    if (markerFile.existsSync()) {
      return canonicalRoot;
    }

    final canonicalMedia = Directory('${canonicalRoot.path}/media')
      ..createSync(recursive: true);
    final roots = <String, Directory>{canonicalRoot.path: canonicalRoot};
    for (final source in sourceRoots) {
      roots[source.path] = source;
    }

    final stats = _MediaReconciliationStats();
    final conflictingRelativePaths = <String>{};

    for (final sourceRoot in roots.values) {
      if (sourceRoot.path == canonicalRoot.path || !sourceRoot.existsSync()) {
        continue;
      }
      final sourceMedia = Directory('${sourceRoot.path}/media');
      if (!sourceMedia.existsSync()) {
        continue;
      }
      _copyMediaUnion(
        source: sourceMedia,
        destination: canonicalMedia,
        stats: stats,
        conflictingRelativePaths: conflictingRelativePaths,
      );
    }

    _repairChatLocators(
      canonicalRoot: canonicalRoot,
      canonicalMedia: canonicalMedia,
      conflictingRelativePaths: conflictingRelativePaths,
      pickedImagesRoot: pickedImagesRoot,
      stats: stats,
    );

    markerFile.writeAsStringSync(jsonEncode(stats.toJson()), flush: true);
    return canonicalRoot;
  }

  static void _copyMediaUnion({
    required Directory source,
    required Directory destination,
    required _MediaReconciliationStats stats,
    required Set<String> conflictingRelativePaths,
  }) {
    for (final entity in source.listSync(recursive: true, followLinks: false)) {
      if (entity is Link) {
        stats.skippedLinks += 1;
        continue;
      }
      if (entity is! File) {
        continue;
      }
      final relative = _relativePath(source.path, entity.path);
      if (relative == null || relative.endsWith('.part')) {
        if (relative?.endsWith('.part') == true) {
          stats.skippedPartialFiles += 1;
        }
        continue;
      }

      final target = File('${destination.path}/$relative');
      if (!target.existsSync()) {
        target.parent.createSync(recursive: true);
        final copied = entity.copySync(target.path);
        final handle = copied.openSync(mode: FileMode.append);
        try {
          handle.flushSync();
        } finally {
          handle.closeSync();
        }
        stats.copiedFiles += 1;
        stats.copiedBytes += copied.lengthSync();
        continue;
      }

      if (_filesEqual(entity, target)) {
        stats.duplicateFiles += 1;
        continue;
      }

      // Never overwrite an existing canonical file with ambiguous legacy data.
      // Every source root remains intact for manual/next-version recovery.
      conflictingRelativePaths.add(relative);
      stats.conflictingFiles += 1;
    }
  }

  static void _repairChatLocators({
    required Directory canonicalRoot,
    required Directory canonicalMedia,
    required Set<String> conflictingRelativePaths,
    required Directory? pickedImagesRoot,
    required _MediaReconciliationStats stats,
  }) {
    final databaseFile = File(
      '${canonicalRoot.path}/sqlite/peerlink_chat.sqlite',
    );
    if (!databaseFile.existsSync()) {
      return;
    }

    final codec = MediaPathCodec(canonicalMedia.path);
    final database = sqlite3.open(databaseFile.path);
    try {
      database.execute('PRAGMA busy_timeout = 5000');
      final tables = database.select(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='chat_messages'",
      );
      if (tables.isEmpty) {
        return;
      }

      final repaired = <String, Map<String, dynamic>>{};
      database.execute('BEGIN IMMEDIATE');
      try {
        final rows = database.select(
          'SELECT id, message_id, peer_id, payload_json FROM chat_messages ORDER BY id',
        );
        for (final row in rows) {
          final rawPayload = row['payload_json'] as String;
          final decoded = jsonDecode(rawPayload);
          if (decoded is! Map) {
            continue;
          }
          final payload = Map<String, dynamic>.from(decoded);
          if (!_isMediaPayload(payload)) {
            continue;
          }
          stats.mediaMessages += 1;

          final peerId =
              (payload['peerId'] as String? ?? row['peer_id'] as String).trim();
          final messageId =
              (payload['id'] as String? ?? row['message_id'] as String).trim();
          if (peerId.isEmpty || messageId.isEmpty) {
            stats.missingMessages += 1;
            continue;
          }

          final persistedPath = payload['localFilePath'] as String?;
          final currentPath = _resolveCanonicalPath(
            codec: codec,
            canonicalMedia: canonicalMedia,
            persistedPath: persistedPath,
          );
          File? source;
          if (currentPath != null && File(currentPath).existsSync()) {
            source = File(currentPath);
          } else {
            final fileName =
                (payload['fileName'] as String?) ??
                (payload['text'] as String?) ??
                '';
            final expectedSizeBytes = payload['fileSizeBytes'] as int?;
            source = _findCanonicalCandidate(
              canonicalMedia: canonicalMedia,
              peerId: peerId,
              messageId: messageId,
              fileName: fileName,
              previousPath: persistedPath,
              expectedSizeBytes: expectedSizeBytes,
              conflictingRelativePaths: conflictingRelativePaths,
            );
            source ??= _findUniqueCanonicalCandidateAcrossPeers(
              canonicalMedia: canonicalMedia,
              messageId: messageId,
              fileName: fileName,
              previousPath: persistedPath,
              expectedSizeBytes: expectedSizeBytes,
              conflictingRelativePaths: conflictingRelativePaths,
            );
            if (source == null &&
                payload['incoming'] != true &&
                pickedImagesRoot != null) {
              final picked = _findPickedOriginal(
                pickedImagesRoot: pickedImagesRoot,
                fileName: fileName,
                expectedSizeBytes: expectedSizeBytes,
              );
              if (picked != null) {
                final target = File(
                  '${canonicalMedia.path}/$peerId/'
                  '$messageId-${_safeMediaFileName(fileName)}',
                );
                target.parent.createSync(recursive: true);
                if (!target.existsSync()) {
                  final copied = picked.copySync(target.path);
                  final handle = copied.openSync(mode: FileMode.append);
                  try {
                    handle.flushSync();
                  } finally {
                    handle.closeSync();
                  }
                  stats.recoveredPickedOriginals += 1;
                  stats.copiedFiles += 1;
                  stats.copiedBytes += copied.lengthSync();
                  source = copied;
                } else if (_filesEqual(picked, target)) {
                  source = target;
                }
              }
            }
          }

          if (source == null) {
            stats.missingMessages += 1;
            continue;
          }

          final relative = _relativePath(canonicalMedia.path, source.path);
          if (relative == null || conflictingRelativePaths.contains(relative)) {
            stats.ambiguousMessages += 1;
            continue;
          }

          final locator = codec.encode(source.path);
          if (locator == null || locator.isEmpty) {
            stats.missingMessages += 1;
            continue;
          }

          final next = Map<String, dynamic>.from(payload)
            ..['localFilePath'] = locator
            ..['transferredBytes'] = null
            ..['sendProgress'] = null
            ..['transferStatus'] = null;
          final thumbnail = _repairThumbnailLocator(
            codec: codec,
            canonicalMedia: canonicalMedia,
            persistedPath: payload['thumbnailPath'] as String?,
          );
          if (thumbnail != null) {
            next['thumbnailPath'] = thumbnail;
          }

          final nextRaw = jsonEncode(next);
          if (nextRaw != rawPayload) {
            database.execute(
              'UPDATE chat_messages SET payload_json = ? WHERE id = ? AND payload_json = ?',
              [nextRaw, row['id'], rawPayload],
            );
            stats.repairedMessages += 1;
          } else {
            stats.alreadyCanonicalMessages += 1;
          }
          repaired['$peerId\u0000$messageId'] = next;
        }

        final summaryTable = database.select(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='chat_summaries'",
        );
        if (summaryTable.isNotEmpty && repaired.isNotEmpty) {
          final summaries = database.select(
            'SELECT peer_id, last_message_json FROM chat_summaries WHERE last_message_json IS NOT NULL',
          );
          for (final row in summaries) {
            final raw = row['last_message_json'] as String?;
            if (raw == null || raw.isEmpty) {
              continue;
            }
            final decoded = jsonDecode(raw);
            if (decoded is! Map) {
              continue;
            }
            final summary = Map<String, dynamic>.from(decoded);
            final peerId =
                (summary['peerId'] as String? ?? row['peer_id'] as String)
                    .trim();
            final messageId = (summary['id'] as String? ?? '').trim();
            final repairedMessage = repaired['$peerId\u0000$messageId'];
            if (repairedMessage == null) {
              continue;
            }
            summary['localFilePath'] = repairedMessage['localFilePath'];
            if (repairedMessage.containsKey('thumbnailPath')) {
              summary['thumbnailPath'] = repairedMessage['thumbnailPath'];
            }
            database.execute(
              'UPDATE chat_summaries SET last_message_json = ? WHERE peer_id = ? AND last_message_json = ?',
              [jsonEncode(summary), row['peer_id'], raw],
            );
            stats.repairedSummaries += 1;
          }
        }

        database.execute('COMMIT');
      } catch (_) {
        database.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      database.close();
    }
  }

  static bool _isMediaPayload(Map<String, dynamic> payload) {
    if (payload['kind'] == 'file') {
      return true;
    }
    if ((payload['fileName'] as String?)?.trim().isNotEmpty == true ||
        (payload['localFilePath'] as String?)?.trim().isNotEmpty == true) {
      return true;
    }
    final transferId = (payload['transferId'] as String? ?? '').trim();
    return transferId.startsWith('dirblob:') ||
        transferId.startsWith('grpblob:');
  }

  static String? _resolveCanonicalPath({
    required MediaPathCodec codec,
    required Directory canonicalMedia,
    required String? persistedPath,
  }) {
    final raw = persistedPath?.trim();
    if (raw == null || raw.isEmpty) {
      return null;
    }
    if (raw.startsWith(MediaPathCodec.prefix)) {
      return codec.resolve(raw);
    }
    if (raw.startsWith('${canonicalMedia.path}/')) {
      return raw;
    }
    final marker = raw.lastIndexOf('/media/');
    if (marker < 0) {
      return null;
    }
    final relative = raw.substring(marker + '/media/'.length);
    if (!_isSafeRelative(relative)) {
      return null;
    }
    return '${canonicalMedia.path}/$relative';
  }

  static File? _findCanonicalCandidate({
    required Directory canonicalMedia,
    required String peerId,
    required String messageId,
    required String fileName,
    required String? previousPath,
    required int? expectedSizeBytes,
    required Set<String> conflictingRelativePaths,
  }) {
    final peerDirectory = Directory('${canonicalMedia.path}/$peerId');
    if (!peerDirectory.existsSync()) {
      return null;
    }

    final exactNames = <String>{
      if (fileName.trim().isNotEmpty)
        '$messageId-${_safeMediaFileName(fileName)}',
      if (previousPath?.trim().isNotEmpty == true)
        File(previousPath!.trim()).uri.pathSegments.last,
    };

    for (final name in exactNames) {
      if (name.isEmpty) {
        continue;
      }
      final candidate = File('${peerDirectory.path}/$name');
      if (_usableCandidate(
        candidate,
        canonicalMedia: canonicalMedia,
        expectedSizeBytes: expectedSizeBytes,
        conflictingRelativePaths: conflictingRelativePaths,
      )) {
        return candidate;
      }
    }

    final prefix = '$messageId-';
    final candidates = <File>[];
    for (final entity in peerDirectory.listSync(followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final name = entity.uri.pathSegments
          .where((part) => part.isNotEmpty)
          .last;
      if (!name.startsWith(prefix) ||
          name.endsWith('.part') ||
          RegExp(r'-thumb(?:-first-visible-v\d+)?\.jpg$').hasMatch(name)) {
        continue;
      }
      if (_usableCandidate(
        entity,
        canonicalMedia: canonicalMedia,
        expectedSizeBytes: expectedSizeBytes,
        conflictingRelativePaths: conflictingRelativePaths,
      )) {
        candidates.add(entity);
      }
    }
    return candidates.length == 1 ? candidates.single : null;
  }

  static File? _findUniqueCanonicalCandidateAcrossPeers({
    required Directory canonicalMedia,
    required String messageId,
    required String fileName,
    required String? previousPath,
    required int? expectedSizeBytes,
    required Set<String> conflictingRelativePaths,
  }) {
    if (!canonicalMedia.existsSync()) {
      return null;
    }
    final exactNames = <String>{
      if (fileName.trim().isNotEmpty)
        '$messageId-${_safeMediaFileName(fileName)}',
      if (previousPath?.trim().isNotEmpty == true)
        File(previousPath!.trim()).uri.pathSegments.last,
    };
    final matches = <String, File>{};
    for (final peer in canonicalMedia.listSync(followLinks: false)) {
      if (peer is! Directory) {
        continue;
      }
      for (final entity in peer.listSync(followLinks: false)) {
        if (entity is! File) {
          continue;
        }
        final name = entity.uri.pathSegments
            .where((part) => part.isNotEmpty)
            .last;
        final exact = exactNames.contains(name);
        final prefix =
            name.startsWith('$messageId-') &&
            !name.endsWith('.part') &&
            !RegExp(r'-thumb(?:-first-visible-v\d+)?\.jpg$').hasMatch(name);
        if (!exact && !prefix) {
          continue;
        }
        if (_usableCandidate(
          entity,
          canonicalMedia: canonicalMedia,
          expectedSizeBytes: expectedSizeBytes,
          conflictingRelativePaths: conflictingRelativePaths,
        )) {
          matches[entity.path] = entity;
        }
      }
    }
    return matches.length == 1 ? matches.values.single : null;
  }

  static File? _findPickedOriginal({
    required Directory pickedImagesRoot,
    required String fileName,
    required int? expectedSizeBytes,
  }) {
    if (expectedSizeBytes == null || expectedSizeBytes <= 0) {
      return null;
    }
    final pickedName = RegExp(
      r'^image_[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}_[0-9]+\.(?:jpeg|jpg|png|heic|mp4|mov)$',
    );
    if (!pickedName.hasMatch(fileName) || !pickedImagesRoot.existsSync()) {
      return null;
    }
    final picked = File('${pickedImagesRoot.path}/$fileName');
    if (!picked.existsSync() || picked.lengthSync() != expectedSizeBytes) {
      return null;
    }
    return picked;
  }

  static bool _usableCandidate(
    File file, {
    required Directory canonicalMedia,
    required int? expectedSizeBytes,
    required Set<String> conflictingRelativePaths,
  }) {
    if (!file.existsSync()) {
      return false;
    }
    final relative = _relativePath(canonicalMedia.path, file.path);
    if (relative == null || conflictingRelativePaths.contains(relative)) {
      return false;
    }
    if (expectedSizeBytes != null &&
        expectedSizeBytes > 0 &&
        file.lengthSync() != expectedSizeBytes) {
      return false;
    }
    return true;
  }

  static String? _repairThumbnailLocator({
    required MediaPathCodec codec,
    required Directory canonicalMedia,
    required String? persistedPath,
  }) {
    final current = _resolveCanonicalPath(
      codec: codec,
      canonicalMedia: canonicalMedia,
      persistedPath: persistedPath,
    );
    if (current == null || !File(current).existsSync()) {
      return null;
    }
    return codec.encode(current);
  }

  static String _safeMediaFileName(String fileName) {
    return fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  }

  static String? _relativePath(String root, String path) {
    final normalizedRoot = root.endsWith('/') ? root : '$root/';
    if (!path.startsWith(normalizedRoot)) {
      return null;
    }
    final relative = path.substring(normalizedRoot.length);
    return _isSafeRelative(relative) ? relative : null;
  }

  static bool _isSafeRelative(String relative) {
    return relative.isNotEmpty &&
        !relative.contains('\\') &&
        !relative.contains('\u0000') &&
        relative
            .split('/')
            .every((part) => part.isNotEmpty && part != '.' && part != '..');
  }

  static bool _filesEqual(File left, File right) {
    if (left.lengthSync() != right.lengthSync()) {
      return false;
    }
    final leftHandle = left.openSync();
    final rightHandle = right.openSync();
    try {
      const chunkSize = 64 * 1024;
      while (true) {
        final a = leftHandle.readSync(chunkSize);
        final b = rightHandle.readSync(chunkSize);
        if (a.length != b.length) {
          return false;
        }
        if (a.isEmpty) {
          return true;
        }
        for (var i = 0; i < a.length; i++) {
          if (a[i] != b[i]) {
            return false;
          }
        }
      }
    } finally {
      leftHandle.closeSync();
      rightHandle.closeSync();
    }
  }
}

class _MediaReconciliationStats {
  int copiedFiles = 0;
  int copiedBytes = 0;
  int duplicateFiles = 0;
  int conflictingFiles = 0;
  int skippedLinks = 0;
  int skippedPartialFiles = 0;
  int recoveredPickedOriginals = 0;
  int mediaMessages = 0;
  int alreadyCanonicalMessages = 0;
  int repairedMessages = 0;
  int repairedSummaries = 0;
  int missingMessages = 0;
  int ambiguousMessages = 0;

  Map<String, int> toJson() => <String, int>{
    'copiedFiles': copiedFiles,
    'copiedBytes': copiedBytes,
    'duplicateFiles': duplicateFiles,
    'conflictingFiles': conflictingFiles,
    'skippedLinks': skippedLinks,
    'skippedPartialFiles': skippedPartialFiles,
    'recoveredPickedOriginals': recoveredPickedOriginals,
    'mediaMessages': mediaMessages,
    'alreadyCanonicalMessages': alreadyCanonicalMessages,
    'repairedMessages': repairedMessages,
    'repairedSummaries': repairedSummaries,
    'missingMessages': missingMessages,
    'ambiguousMessages': ambiguousMessages,
  };
}
