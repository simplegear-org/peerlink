// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import 'package:peerlink/core/runtime/diagnostic_log.dart' as diag;
import 'package:peerlink/features/chat/domain/message.dart';
import 'chat_media_outbound_service.dart';
import '../../media/application/local_media_access.dart';

class ChatMediaThumbnailService {
  static const String thumbnailSuffix = '-thumb-first-visible-v2.jpg';
  static const int thumbnailWidth = 640;
  static const int thumbnailHeight = 440;
  static const MethodChannel _channel = MethodChannel(
    'peerlink/media_thumbnail/methods',
  );

  const ChatMediaThumbnailService({
    this.openMedia,
    this.acquireMedia,
    this.saveMediaFile,
    this.findThumbnail,
    this.linkThumbnail,
  });
  final Future<String?> Function(String? sourcePath)? findThumbnail;
  final Future<void> Function(String sourcePath, String thumbnailPath)?
  linkThumbnail;
  final Future<String?> Function(String? path)? openMedia;
  final Future<LocalMediaLease?> Function(String? path)? acquireMedia;
  final ChatMediaSaveFile? saveMediaFile;

  Future<String?> ensureThumbnail(Message message) async {
    if ((openMedia == null && acquireMedia == null) || saveMediaFile == null) {
      return _ensurePlainThumbnail(message);
    }
    try {
      return await _ensureCanonicalThumbnail(message);
    } catch (error) {
      diag.log(
        '[chat_media] thumbnail import failed type=${error.runtimeType}',
        name: 'chat',
        level: 900,
      );
      return null;
    }
  }

  Future<String?> _ensureCanonicalThumbnail(Message message) async {
    if (!message.isVideo && !message.isImage) return null;
    final existing = message.thumbnailPath;
    if (existing?.endsWith('.plm') == true && await File(existing!).exists()) {
      return existing;
    }
    final shared = await findThumbnail?.call(message.localFilePath);
    if (shared != null) {
      return saveMediaFile!(
        peerId: message.peerId,
        messageId: '${message.id}:thumbnail',
        fileName: thumbnailSuffix,
        sourcePath: shared,
      );
    }
    final lease = await acquireMedia?.call(message.localFilePath);
    try {
      final readable = acquireMedia == null
          ? await openMedia!(message.localFilePath)
          : lease?.path;
      if (readable == null) return null;
      final runtime = Message.fromJson({
        ...message.toJson(),
        'localFilePath': readable,
        'thumbnailPath': null,
      });
      final generated = await _ensurePlainThumbnail(
        runtime,
        opaqueTemporaryNames: true,
      );
      if (generated == null) return null;
      try {
        final thumbnail = await saveMediaFile!(
          peerId: message.peerId,
          messageId: '${message.id}:thumbnail',
          fileName: thumbnailSuffix,
          sourcePath: generated,
        );
        if (message.localFilePath != null) {
          await linkThumbnail?.call(message.localFilePath!, thumbnail);
        }
        return thumbnail;
      } finally {
        if (await File(generated).exists()) await File(generated).delete();
      }
    } finally {
      await lease?.release();
    }
  }

  Future<String?> _ensurePlainThumbnail(
    Message message, {
    bool opaqueTemporaryNames = false,
  }) async {
    final mediaKind = _mediaKind(message);
    if (message.kind != MessageKind.file || mediaKind == null) {
      return null;
    }
    final existing = message.thumbnailPath?.trim();
    if (existing != null &&
        existing.isNotEmpty &&
        existing.endsWith(thumbnailSuffix)) {
      try {
        if (await File(existing).exists()) {
          _logThumbnailEvent(message, event: 'hit-existing', path: existing);
          return existing;
        }
        _logThumbnailEvent(
          message,
          event: 'stored-path-missing',
          path: existing,
        );
      } catch (_) {
        // Regenerate below.
      }
    }

    final sourcePath = message.localFilePath?.trim();
    if (sourcePath == null || sourcePath.isEmpty) {
      return null;
    }
    final sourceFile = File(sourcePath);
    try {
      if (!await sourceFile.exists()) {
        _logThumbnailEvent(message, event: 'source-missing');
        return null;
      }
    } catch (_) {
      _logThumbnailEvent(message, event: 'source-check-failed');
      return null;
    }

    final destinationPath = _thumbnailPath(
      sourcePath: sourcePath,
      messageId: message.id,
      opaqueTemporaryName: opaqueTemporaryNames,
    );
    if (destinationPath == null) {
      return null;
    }
    try {
      final destination = File(destinationPath);
      if (await destination.exists()) {
        _logThumbnailEvent(
          message,
          event: 'hit-destination',
          path: destination.path,
        );
        return destination.path;
      }
    } catch (_) {
      _logThumbnailEvent(message, event: 'destination-check-failed');
      return null;
    }

    final stopwatch = Stopwatch()..start();
    var published = false;
    try {
      if (mediaKind == _ThumbnailMediaKind.image) {
        final nativeGenerated = await _generateNativeImageThumbnail(
          sourcePath: sourcePath,
          destinationPath: destinationPath,
        );
        if (nativeGenerated != null) {
          published = true;
          _logGenerated(
            message,
            nativeGenerated,
            stopwatch.elapsedMilliseconds,
          );
          return nativeGenerated;
        }
        final generated = await Isolate.run(
          () => _generateImageThumbnail(
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            maxWidth: thumbnailWidth,
            maxHeight: thumbnailHeight,
          ),
        );
        final result = generated ? destinationPath : null;
        published = result != null;
        _logGenerated(message, result, stopwatch.elapsedMilliseconds);
        return result;
      }

      if (mediaKind == _ThumbnailMediaKind.video) {
        final generated = await _generateNativeVideoThumbnail(
          sourcePath: sourcePath,
          destinationPath: destinationPath,
        );
        published = generated != null;
        _logGenerated(message, generated, stopwatch.elapsedMilliseconds);
        return generated;
      }
      return null;
    } finally {
      // A native encoder may write partial output before returning false or
      // throwing. Canonical output uses a fresh opaque path in the media
      // runtime; failure must not leave that plaintext until runtime expiry.
      if (opaqueTemporaryNames && !published) {
        final partial = File(destinationPath);
        if (await partial.exists()) await partial.delete();
      }
    }
  }

  Future<String?> _generateNativeVideoThumbnail({
    required String sourcePath,
    required String destinationPath,
  }) async {
    try {
      final success = await _channel
          .invokeMethod<bool>('generateVideoThumbnail', <String, Object>{
            'sourcePath': sourcePath,
            'destinationPath': destinationPath,
            'maxWidth': thumbnailWidth,
            'maxHeight': thumbnailHeight,
          });
      return success == true ? destinationPath : null;
    } catch (error) {
      diag.log(
        '[chat_media] thumbnail native-video failed type=${error.runtimeType}',
        name: 'chat',
        level: 900,
      );
      return null;
    }
  }

  void _logGenerated(Message message, String? path, int elapsedMs) {
    _logThumbnailEvent(
      message,
      event: path == null ? 'generated-failed' : 'generated',
      path: path,
      elapsedMs: elapsedMs,
    );
  }

  void _logThumbnailEvent(
    Message message, {
    required String event,
    String? path,
    int? elapsedMs,
  }) {
    diag.log(
      '[chat_media] thumbnail event=$event elapsedMs=${elapsedMs ?? -1}',
      name: 'chat',
      level: 900,
    );
  }

  _ThumbnailMediaKind? _mediaKind(Message message) {
    final mime = message.mimeType?.trim().toLowerCase();
    if (mime != null && mime.startsWith('image/')) {
      return _ThumbnailMediaKind.image;
    }
    if (mime != null && mime.startsWith('video/')) {
      return _ThumbnailMediaKind.video;
    }
    if (message.isImage) {
      return _ThumbnailMediaKind.image;
    }
    if (message.isVideo) {
      return _ThumbnailMediaKind.video;
    }
    return null;
  }

  Future<String?> _generateNativeImageThumbnail({
    required String sourcePath,
    required String destinationPath,
  }) async {
    try {
      final generated = await _channel
          .invokeMethod<bool>('generateImageThumbnail', <String, Object>{
            'sourcePath': sourcePath,
            'destinationPath': destinationPath,
            'maxWidth': thumbnailWidth,
            'maxHeight': thumbnailHeight,
          });
      return generated == true ? destinationPath : null;
    } catch (error) {
      diag.log(
        '[chat_media] thumbnail native-image failed type=${error.runtimeType}',
        name: 'chat',
        level: 900,
      );
      return null;
    }
  }

  String? _thumbnailPath({
    required String sourcePath,
    required String messageId,
    bool opaqueTemporaryName = false,
  }) {
    final parent = File(sourcePath).parent.path;
    if (parent.isEmpty) {
      return null;
    }
    if (opaqueTemporaryName) {
      final random = Random.secure();
      final id = List.generate(
        16,
        (_) => random.nextInt(256),
      ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
      return '$parent/$id.stage';
    }
    final safeId = messageId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return '$parent/$safeId$thumbnailSuffix';
  }
}

enum _ThumbnailMediaKind { image, video }

bool _generateImageThumbnail({
  required String sourcePath,
  required String destinationPath,
  required int maxWidth,
  required int maxHeight,
}) {
  try {
    final bytes = File(sourcePath).readAsBytesSync();
    final decoded = img.decodeImage(Uint8List.fromList(bytes));
    if (decoded == null) {
      return false;
    }
    final oriented = img.bakeOrientation(decoded);
    final scale = [
      maxWidth / oriented.width,
      maxHeight / oriented.height,
      1.0,
    ].reduce((a, b) => a < b ? a : b);
    final resized = img.copyResize(
      oriented,
      width: (oriented.width * scale).round().clamp(1, maxWidth),
      height: (oriented.height * scale).round().clamp(1, maxHeight),
      interpolation: img.Interpolation.average,
    );
    File(destinationPath)
      ..createSync(recursive: true)
      ..writeAsBytesSync(img.encodeJpg(resized, quality: 76), flush: true);
    return true;
  } catch (_) {
    return false;
  }
}
