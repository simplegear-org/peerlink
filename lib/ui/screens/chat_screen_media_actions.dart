// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import '../../features/media/application/media_picker_access.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:saver_gallery/saver_gallery.dart';

import '../../core/relay/relay_models.dart';
import '../../core/relay/relay_transfer_status.dart';
import '../../core/runtime/app_file_logger.dart';
import '../../core/runtime/media_gallery_service.dart';
import '../localization/app_strings.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import '../state/chat_controller.dart';
import '../widgets/message_file_availability_cache.dart';
import '../widgets/local_media_scope.dart';
import 'media_viewer_screen.dart';

class ChatScreenMediaActions {
  final MediaGalleryService _mediaGalleryService;

  const ChatScreenMediaActions({
    MediaGalleryService mediaGalleryService = const MediaGalleryService(),
  }) : _mediaGalleryService = mediaGalleryService;

  Future<void> handleFileTap({
    required BuildContext context,
    required Chat chat,
    required ChatController controller,
    required Message message,
  }) async {
    try {
      final activeMessage = chat.messages.firstWhere(
        (item) => item.id == message.id,
        orElse: () => message,
      );
      final localFile = activeMessage.localFile;
      final hasLocalFile = localFile != null && await localFile.exists();
      final hasEmbeddedBytes = activeMessage.fileBytes != null;
      final canRestoreFromBytes =
          !hasLocalFile &&
          hasEmbeddedBytes &&
          activeMessage.kind == MessageKind.file;
      if (controller.isIncomingRelayMediaRestoreInProgress(activeMessage)) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.strings.mediaStillLoading)),
        );
        return;
      }

      if (activeMessage.isMedia && (hasLocalFile || hasEmbeddedBytes)) {
        if (!context.mounted) return;
        await _openMediaViewer(
          controller: controller,
          context: context,
          chat: chat,
          messageId: activeMessage.id,
        );
        return;
      }

      if (canRestoreFromBytes) {
        try {
          final restoredPath = await controller.restoreMediaFromEmbedded(
            chat.peerId,
            activeMessage,
          );
          if (restoredPath != null && restoredPath.isNotEmpty) {
            final restoredFile = File(restoredPath);
            if (await restoredFile.exists()) {
              MessageFileAvailabilityCache.update(restoredPath, true);
              final refreshed = _currentMessage(
                chat,
                message.id,
                fallback: activeMessage,
              );
              if (!context.mounted) return;
              if (refreshed.isMedia) {
                await _openMediaViewer(
                  controller: controller,
                  context: context,
                  chat: chat,
                  messageId: refreshed.id,
                );
              } else {
                await openFileMessage(context: context, message: refreshed);
              }
              return;
            }
          }
        } catch (_) {}
      }

      if (!hasLocalFile && activeMessage.kind == MessageKind.file) {
        try {
          final restoredPath = chat.isGroup
              ? await controller.restoreGroupBlobMedia(activeMessage)
              : await controller.restoreDirectBlobMedia(activeMessage);
          if (restoredPath != null && restoredPath.isNotEmpty) {
            final restoredFile = File(restoredPath);
            if (await restoredFile.exists()) {
              MessageFileAvailabilityCache.update(restoredPath, true);
              final refreshed = _currentMessage(
                chat,
                activeMessage.id,
                fallback: activeMessage,
              );
              if (!context.mounted) return;
              if (refreshed.isMedia) {
                await _openMediaViewer(
                  controller: controller,
                  context: context,
                  chat: chat,
                  messageId: refreshed.id,
                );
              } else {
                await openFileMessage(context: context, message: refreshed);
              }
              return;
            }
          }
        } catch (_) {}
      }

      if (controller.isIncomingRelayMediaRestoreFailed(activeMessage) &&
          !hasLocalFile &&
          !canRestoreFromBytes) {
        if (!context.mounted) return;
        final statusText = context.strings.translateTransferStatus(
          activeMessage.transferStatus,
        );
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(statusText)));
        return;
      }

      if (!context.mounted) return;
      if (activeMessage.isMedia) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.strings.mediaUnavailable)),
        );
        return;
      }

      await openFileMessage(context: context, message: activeMessage);
    } catch (error) {
      AppFileLogger.log(
        '[chat_ui] handleFileTap failed messageId=${message.id} error=$error',
      );
      if (!context.mounted) {
        return;
      }
      final statusText = error is RelayUnavailableException
          ? (error.isNotConfigured
                ? context.strings.relayNotConfigured
                : context.strings.relayUnavailable)
          : context.strings.downloadError;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(statusText)));
    }
  }

  Message _currentMessage(
    Chat chat,
    String messageId, {
    required Message fallback,
  }) {
    return chat.messages.firstWhere(
      (item) => item.id == messageId,
      orElse: () => fallback,
    );
  }

  Future<void> _openMediaViewer({
    required ChatController controller,
    required BuildContext context,
    required Chat chat,
    required String messageId,
  }) async {
    final mediaMessages = controller
        .visibleMessages(chat)
        .where((item) => item.isMedia)
        .toList(growable: false);
    final initialIndex = mediaMessages.indexWhere(
      (item) => item.id == messageId,
    );
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MediaViewerScreen(
          mediaMessages: mediaMessages,
          initialIndex: initialIndex == -1 ? 0 : initialIndex,
        ),
      ),
    );
  }

  Future<void> openFileMessage({
    required BuildContext context,
    required Message message,
  }) async {
    final access = LocalMediaScope.maybeOf(context);
    final lease = await LocalMediaScope.acquireShared(
      context,
      message.localFilePath,
    );
    try {
      final file = access == null
          ? message.localFile
          : lease == null
          ? null
          : File(lease.path);
      if (file == null || !await file.exists()) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.strings.fileUnavailableOpen)),
        );
        return;
      }
      await SharePlus.instance.share(
        ShareParams(
          text: message.fileName ?? message.text,
          files: [
            XFile(
              file.path,
              mimeType: message.mimeType,
              name: message.fileName,
            ),
          ],
          fileNameOverrides: [message.fileName ?? message.text],
        ),
      );
    } finally {
      await lease?.release();
    }
  }

  Future<void> saveMediaToGallery({
    required BuildContext context,
    required Chat chat,
    required ChatController controller,
    required Message message,
  }) async {
    final access = LocalMediaScope.maybeOf(context);
    final strings = context.strings;
    if (!Platform.isAndroid && !Platform.isIOS) {
      throw UnsupportedError('save to gallery unsupported on this platform');
    }

    final activeMessage = chat.messages.firstWhere(
      (item) => item.id == message.id,
      orElse: () => message,
    );
    if (!activeMessage.isMedia || activeMessage.kind != MessageKind.file) {
      throw StateError('message is not media');
    }

    File? file = activeMessage.localFile;
    if (file == null || !await file.exists()) {
      final restoredPath = chat.isGroup
          ? await controller.restoreGroupBlobMedia(activeMessage)
          : await controller.restoreDirectBlobMedia(activeMessage);
      if (restoredPath == null || restoredPath.isEmpty) {
        throw StateError(strings.mediaUnavailable);
      }
      file = File(restoredPath);
      if (!await file.exists()) {
        throw StateError(strings.mediaUnavailable);
      }
      MessageFileAvailabilityCache.update(restoredPath, true);
    }

    final fileName = activeMessage.fileName?.trim().isNotEmpty == true
        ? activeMessage.fileName!.trim()
        : '${activeMessage.id}.${activeMessage.fileExtension ?? 'bin'}';
    final lease = await access?.acquireMedia(file.path);
    if (access != null && lease == null) {
      throw StateError(strings.mediaUnavailable);
    }
    final readable = lease?.path ?? file.path;
    try {
      if (Platform.isIOS) {
        await _mediaGalleryService.saveMedia(
          filePath: readable,
          fileName: fileName,
        );
        return;
      }
      final result = await SaverGallery.saveFile(
        filePath: readable,
        fileName: fileName,
        albumPath: 'Pictures/PeerLink',
        skipIfExists: false,
      );
      if (!result.isSuccess) {
        throw StateError(result.errorMessage ?? 'save failed');
      }
    } finally {
      await lease?.release();
    }
  }

  Future<void> pickAndSendGalleryMedia({
    required BuildContext context,
    required ChatController controller,
    required String peerId,
    required int maxFileSize,
    required void Function(String message) showPlaceholder,
    Message? replyTo,
  }) async {
    final strings = context.strings;
    final List<PickedMediaFile> files;
    final messenger = ScaffoldMessenger.of(context);
    ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? preparing;
    var preparingCount = 0;
    var failedCount = 0;
    String? firstError;
    try {
      files = await LocalMediaScope.pickerOf(context).pickMedia(
        kind: MediaPickerKind.media,
        maxBytes: maxFileSize,
        onPreparingFile: (file) async {
          preparingCount++;
          if (!context.mounted) return;
          try {
            await controller.sendFile(
              peerId,
              fileName: file.name,
              preparingFilePath: file.canonicalPath,
              fileSizeBytes: file.size,
              mimeType: _mimeTypeForFile(file.name, null),
              replyTo: replyTo,
            );
          } catch (error) {
            failedCount++;
            firstError ??= strings.downloadError;
            AppFileLogger.log(
              '[chat_ui] enqueue media failed type=${error.runtimeType}',
            );
          }
        },
        onPreparationChanged: (active) {
          if (!context.mounted) return;
          if (active) {
            preparing = messenger.showSnackBar(
              SnackBar(
                duration: const Duration(days: 1),
                content: Row(
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        strings.translateTransferStatus(
                          RelayTransferStatus.outgoingPreparing,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          } else {
            preparing?.close();
          }
        },
      );
    } on FormatException {
      if (context.mounted) showPlaceholder(strings.fileTooLarge);
      return;
    } catch (_) {
      AppFileLogger.log('[media] picker handoff failed');
      if (context.mounted) showPlaceholder(strings.downloadError);
      return;
    } finally {
      preparing?.close();
    }
    if (!context.mounted) return;
    if (files.isEmpty) {
      AppFileLogger.log('[chat_ui] media pick cancelled');
      return;
    }
    AppFileLogger.log('[chat_ui] media pick count=${files.length}');

    for (final file in preparingCount == 0 ? files : <PickedMediaFile>[]) {
      final path = file.path;
      if (path.isEmpty || file.name.isEmpty) {
        AppFileLogger.log('[chat_ui] media skip missing source');
        continue;
      }
      final fileSize = await file.length();
      if (fileSize > maxFileSize) {
        AppFileLogger.log('[chat_ui] media rejected by size policy');
        showPlaceholder(strings.fileTooLarge);
        continue;
      }

      try {
        AppFileLogger.log('[chat_ui] media enqueue size=$fileSize');
        await controller.sendFile(
          peerId,
          fileName: file.name,
          filePath: path,
          fileSizeBytes: fileSize,
          mimeType: _mimeTypeForFile(file.name, file.extension),
          replyTo: replyTo,
        );
      } catch (error) {
        failedCount += 1;
        firstError ??= error.toString();
        AppFileLogger.log(
          '[chat_ui] enqueue media failed type=${error.runtimeType}',
        );
      }
    }

    if (!context.mounted) return;
    if (failedCount > 0) {
      final total = files.length;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.strings.addFilesFailed(failedCount, total, firstError),
          ),
        ),
      );
    }
  }

  String? _mimeTypeForFile(String fileName, String? extension) {
    final ext = (extension ?? '').trim().toLowerCase();
    final name = fileName.trim().toLowerCase();
    final normalizedExt = ext.isNotEmpty
        ? ext
        : (name.contains('.') ? name.split('.').last : '');
    switch (normalizedExt) {
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'png':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'heic':
        return 'image/heic';
      case 'heif':
        return 'image/heif';
      case 'gif':
        return 'image/gif';
      case 'bmp':
        return 'image/bmp';
      case 'mp4':
        return 'video/mp4';
      case 'mov':
        return 'video/quicktime';
      case 'm4v':
        return 'video/x-m4v';
      case 'webm':
        return 'video/webm';
      case 'mkv':
        return 'video/x-matroska';
      case 'avi':
        return 'video/x-msvideo';
      default:
        return null;
    }
  }
}
