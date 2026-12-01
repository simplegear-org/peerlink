// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import 'dart:isolate';
import '../../features/media/infrastructure/canonical_media_store.dart';

import 'app_file_logger.dart';
import 'storage_service_paths.dart';

class StorageServiceMedia {
  const StorageServiceMedia({
    required this.mediaDirectory,
    this.canonical,
    required this.loadAllChatSummaries,
    required this.readChatMessages,
    required this.writeChatMessages,
    required this.saveChatSummaryMap,
  });

  final Directory? mediaDirectory;
  final CanonicalMediaStore? canonical;
  final Future<List<Map<String, dynamic>>> Function() loadAllChatSummaries;
  final Future<List<Map<String, dynamic>>> Function(String peerId)
  readChatMessages;
  final Future<void> Function(
    String peerId,
    List<Map<String, dynamic>> messages,
  )
  writeChatMessages;
  final Future<void> Function(String peerId, Map<String, dynamic> json)
  saveChatSummaryMap;

  Future<String> saveBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required List<int> bytes,
  }) async {
    if (canonical != null) {
      return canonical!.saveBytes(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        bytes: bytes,
      );
    }
    File? temporary;
    try {
      final peerDir = await _ensurePeerDirectory(peerId);
      if (peerDir == null) {
        AppFileLogger.log(
          '[storage_media] saveBytes failed peerId=$peerId '
          'messageId=$messageId fileName=$fileName '
          'destinationPath=unavailable exception=media-directory-null',
        );
        return '';
      }

      final safeName = StorageServicePaths.safeMediaFileName(fileName);
      final file = File('${peerDir.path}/$messageId-$safeName');
      temporary = File('${file.path}.part');
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(file.path);
      return file.path;
    } catch (error, stackTrace) {
      try {
        if (temporary != null && await temporary.exists()) {
          await temporary.delete();
        }
      } catch (cleanupError) {
        AppFileLogger.log(
          '[storage_media] temporary cleanup failed '
          'peerId=$peerId messageId=$messageId error=$cleanupError',
        );
      }
      AppFileLogger.log(
        '[storage_media] saveBytes failed peerId=$peerId '
        'messageId=$messageId fileName=$fileName '
        'destinationPath=${_destinationPath(peerId, messageId, fileName)} '
        'exception=$error stackTrace=$stackTrace',
      );
      return '';
    }
  }

  Future<String> saveFile({
    required String peerId,
    required String messageId,
    required String fileName,
    required String sourcePath,
  }) async {
    if (canonical != null) {
      return canonical!.saveFile(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        sourcePath: sourcePath,
      );
    }
    try {
      final sourceFile = File(sourcePath);
      if (!await sourceFile.exists()) {
        AppFileLogger.log(
          '[storage_media] saveFile failed peerId=$peerId '
          'messageId=$messageId fileName=$fileName sourcePath=$sourcePath '
          'destinationPath=${_destinationPath(peerId, messageId, fileName)} '
          'exception=source-missing',
        );
        return '';
      }

      final peerDir = await _ensurePeerDirectory(peerId);
      if (peerDir == null) {
        AppFileLogger.log(
          '[storage_media] saveFile failed peerId=$peerId '
          'messageId=$messageId fileName=$fileName sourcePath=$sourcePath '
          'destinationPath=unavailable exception=media-directory-null',
        );
        return '';
      }

      final safeName = StorageServicePaths.safeMediaFileName(fileName);
      final destination = File('${peerDir.path}/$messageId-$safeName');
      if (await destination.exists()) {
        return destination.path;
      }

      await sourceFile.copy(destination.path);
      return destination.path;
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[storage_media] saveFile failed peerId=$peerId '
        'messageId=$messageId fileName=$fileName sourcePath=$sourcePath '
        'destinationPath=${_destinationPath(peerId, messageId, fileName)} '
        'exception=$error stackTrace=$stackTrace',
      );
      return '';
    }
  }

  Future<void> deleteFile(
    String? path, {
    String? peerId,
    String? messageId,
  }) async {
    if (canonical != null) {
      return canonical!.deleteFile(path, peerId: peerId, messageId: messageId);
    }
    if (path == null || path.isEmpty) {
      return;
    }

    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Diagnostics disabled.
    }
  }

  Future<void> deletePeerDirectory(String peerId) async {
    if (canonical != null) return canonical!.deletePeer(peerId);
    try {
      final currentMediaDirectory = mediaDirectory;
      if (currentMediaDirectory == null) {
        return;
      }
      final directory = Directory('${currentMediaDirectory.path}/$peerId');
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } catch (_) {
      // Diagnostics disabled.
    }
  }

  bool isManagedPath(String? path) {
    if (path == null || path.isEmpty) {
      return false;
    }
    final currentMediaDirectory = mediaDirectory;
    if (currentMediaDirectory == null) {
      return false;
    }
    return path.startsWith('${currentMediaDirectory.path}/');
  }

  Future<void> clearManagedStorage() async {
    final summaries = await loadAllChatSummaries();
    for (final summary in summaries) {
      final peerId = (summary['peerId'] as String? ?? '').trim();
      if (peerId.isEmpty) {
        continue;
      }

      final messages = await readChatMessages(peerId);
      var changedMessages = false;
      for (final message in messages) {
        if ((message['thumbnailPath'] as String?)?.isNotEmpty == true) {
          message['thumbnailPath'] = null;
          changedMessages = true;
        }
        if ((message['localFilePath'] as String?)?.isNotEmpty == true) {
          message['localFilePath'] = null;
          changedMessages = true;
        }
      }
      if (changedMessages) {
        await writeChatMessages(peerId, messages);
      }

      if ((summary['avatarPath'] as String?)?.isNotEmpty == true) {
        final updated = Map<String, dynamic>.from(summary)
          ..['avatarPath'] = null;
        await saveChatSummaryMap(peerId, updated);
      }
    }

    if (canonical != null) {
      await canonical!.clear();
      return;
    }
    final currentMediaDirectory = mediaDirectory;
    if (currentMediaDirectory != null && await currentMediaDirectory.exists()) {
      await currentMediaDirectory.delete(recursive: true);
      await currentMediaDirectory.create(recursive: true);
    }
  }

  Future<int> directorySize(Directory? directory) async {
    if (directory == null || !await directory.exists()) {
      return 0;
    }
    return Isolate.run(() => _directorySizeSync(directory.path));
  }

  Future<String?> recoverLegacyMedia({
    required String peerId,
    required String messageId,
    required String fileName,
    String? previousPath,
    bool allowPickedImageRecovery = false,
    int? expectedSizeBytes,
  }) async {
    if (mediaDirectory == null) {
      throw StateError('Media storage is not initialized');
    }

    final safeName = StorageServicePaths.safeMediaFileName(fileName);
    if (canonical case final owner?) {
      // A completed canonical owner may resolve historical locators through its
      // encrypted index, but must never restart legacy filesystem discovery.
      final candidates = [
        if (previousPath?.isNotEmpty == true) owner.paths.resolve(previousPath),
        owner.resolveLegacyPath(
          '${mediaDirectory!.path}/$peerId/$messageId-$safeName',
        ),
      ];
      for (final resolved in candidates) {
        if (resolved != null &&
            resolved.startsWith('${mediaDirectory!.path}/objects/') &&
            await File(resolved).exists()) {
          return resolved;
        }
      }
      return null;
    }
    final prev = previousPath?.trim();
    final exactCandidates = <String>{
      '$messageId-$safeName',
      if (prev != null && prev.isNotEmpty) File(prev).uri.pathSegments.last,
    };
    final prefix = '$messageId-';

    File? source;
    for (final path in <String>{
      '${mediaDirectory!.path}/$peerId',
      ...StorageServicePaths.legacyMediaCandidateDirectories(
        peerId: peerId,
        previousPath: previousPath,
        currentMediaRoot: mediaDirectory!.path,
      ),
    }) {
      source = await _findLegacySourceFile(
        directoryPath: path,
        exactCandidates: exactCandidates,
        prefix: prefix,
      );
      if (source != null) {
        break;
      }
    }

    if (source == null &&
        allowPickedImageRecovery &&
        expectedSizeBytes != null &&
        expectedSizeBytes > 0) {
      final container = StorageServicePaths.iosContainerForMediaRoot(
        mediaDirectory!.path,
      );
      // Native picker-generated UUID + timestamp names identify an immutable
      // local picked original. Never use generic user filenames or incoming media.
      final pickedName = RegExp(
        r'^image_[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}_[0-9]+\.(?:jpeg|jpg|png|heic|mp4|mov)$',
      );
      if (container != null && pickedName.hasMatch(fileName)) {
        final picked = File('$container/Documents/picked_images/$fileName');
        if (await picked.exists() &&
            await picked.length() == expectedSizeBytes) {
          source = picked;
        }
      }
    }
    if (source == null) return null;

    if (canonical == null && isManagedPath(source.path)) return source.path;

    final copiedPath = await saveFile(
      peerId: peerId,
      messageId: messageId,
      fileName: fileName,
      sourcePath: source.path,
    );
    if (copiedPath.isEmpty) {
      throw FileSystemException('Local media migration failed');
    }
    return copiedPath;
  }

  Future<Directory?> _ensurePeerDirectory(String peerId) async {
    final currentMediaDirectory = mediaDirectory;
    if (currentMediaDirectory == null) {
      return null;
    }

    final peerDir = Directory('${currentMediaDirectory.path}/$peerId');
    await peerDir.create(recursive: true);
    return peerDir;
  }

  String _destinationPath(String peerId, String messageId, String fileName) {
    final currentMediaDirectory = mediaDirectory;
    final safeName = StorageServicePaths.safeMediaFileName(fileName);
    if (currentMediaDirectory == null) {
      return 'unavailable';
    }
    return '${currentMediaDirectory.path}/$peerId/$messageId-$safeName';
  }

  Future<File?> _findLegacySourceFile({
    required String directoryPath,
    required Set<String> exactCandidates,
    required String prefix,
  }) async {
    final dir = Directory(directoryPath);
    if (!await dir.exists()) {
      return null;
    }

    for (final name in exactCandidates) {
      if (name.isEmpty) {
        continue;
      }
      final file = File('${dir.path}/$name');
      if (await file.exists()) {
        return file;
      }
    }

    try {
      final entries = await dir.list().where((entity) {
        if (entity is! File) {
          return false;
        }
        final segments = entity.uri.pathSegments;
        final name = segments.isEmpty ? '' : segments.last;
        return name.startsWith(prefix) &&
            !name.endsWith('.part') &&
            !RegExp(r'-thumb(?:-first-visible-v\d+)?\.jpg$').hasMatch(name);
      }).toList();
      if (entries.isNotEmpty) {
        return entries.first as File;
      }
    } catch (error) {
      AppFileLogger.log(
        '[storage_media] local scan failed type=${error.runtimeType}',
      );
      rethrow;
    }

    return null;
  }
}

int _directorySizeSync(String directoryPath) {
  final directory = Directory(directoryPath);
  if (!directory.existsSync()) {
    return 0;
  }

  var total = 0;
  try {
    for (final entity in directory.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) {
        continue;
      }
      try {
        total += entity.lengthSync();
      } catch (_) {
        // Best effort size calculation.
      }
    }
  } catch (_) {
    // Best effort size calculation.
  }
  return total;
}
