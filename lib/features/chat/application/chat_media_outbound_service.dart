// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:typed_data';
import '../../media/application/local_media_access.dart';

import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_media_file_reader.dart';
import '../../../core/runtime/app_file_logger.dart';
import '../../../core/runtime/structured_diagnostic.dart';

typedef ChatMediaProgressUpdater =
    Future<void> Function(
      String peerId,
      String messageId, {
      required int sentBytes,
      required int? totalBytes,
      required String statusText,
    });

typedef ChatMediaSaveFile =
    Future<String> Function({
      required String peerId,
      required String messageId,
      required String fileName,
      required String sourcePath,
    });

typedef ChatMediaSaveBytes =
    Future<String> Function({
      required String peerId,
      required String messageId,
      required String fileName,
      required Uint8List bytes,
    });

class ChatMediaOutboundUploadResult {
  final String blobId;
  final List<String> relayServers;
  final Uint8List originalBytes;

  const ChatMediaOutboundUploadResult({
    required this.blobId,
    required this.relayServers,
    required this.originalBytes,
  });
}

class ChatMediaLocalSaveResult {
  final String? localPath;
  final String? thumbnailPath;

  const ChatMediaLocalSaveResult({this.localPath, this.thumbnailPath});
}

class ChatMediaOutboundService {
  ChatMediaOutboundService({
    this.openMedia,
    this.acquireMedia,
    this.readMediaBytes,
    required ChatRuntimeApi facade,
    required RelayMediaTransferService relayMediaTransfer,
  }) : _facade = facade,
       _relayMediaTransfer = relayMediaTransfer;

  final ChatRuntimeApi _facade;
  final RelayMediaTransferService _relayMediaTransfer;

  final Future<String?> Function(String? path)? openMedia;
  final Future<LocalMediaLease?> Function(String? path)? acquireMedia;
  final Future<Uint8List> Function(String path, int maxBytes)? readMediaBytes;

  Future<ChatMediaOutboundUploadResult> prepareAndUpload({
    required String chatPeerId,
    required String messageId,
    required String fileName,
    required Uint8List? fileBytes,
    required String? filePath,
    required int fileSizeBytes,
    required String? mimeType,
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required ChatMediaProgressUpdater updateFileProgress,
    required void Function(String message) logQueue,
    required bool Function() isCancelled,
    Future<Uint8List> Function(Uint8List plainBytes)? transformPayload,
  }) => AppFileLogger.context.trace(
    DiagnosticEventCode.mediaPrepare,
    DiagnosticComponent.media,
    DiagnosticStage.operation,
    () async {
      final diagnostic = AppFileLogger.context;
      final sizeRange = fileSizeBytes < 1024 * 1024
          ? DiagnosticSizeRange.under1MiB
          : fileSizeBytes < 16 * 1024 * 1024
          ? DiagnosticSizeRange.under16MiB
          : fileSizeBytes < 64 * 1024 * 1024
          ? DiagnosticSizeRange.under64MiB
          : DiagnosticSizeRange.atLeast64MiB;
      final attachment = mimeType?.startsWith('video/') == true
          ? DiagnosticAttachment.video
          : mimeType?.startsWith('image/') == true
          ? DiagnosticAttachment.image
          : mimeType?.startsWith('audio/') == true
          ? DiagnosticAttachment.audio
          : DiagnosticAttachment.file;
      logQueue(
        'upload prepare '
        'size=$fileSizeBytes path=${filePath?.isNotEmpty == true} '
        'bytes=${fileBytes?.length ?? 0} media=${_relayMediaTransfer.runtimeType}',
      );
      await updateFileProgress(
        chatPeerId,
        messageId,
        sentBytes: 0,
        totalBytes: fileSizeBytes,
        statusText: RelayTransferStatus.outgoingPreparing,
      );

      final timing = Stopwatch()..start();
      final originalBytes = await diagnostic.trace<Uint8List>(
        DiagnosticEventCode.mediaImport,
        DiagnosticComponent.media,
        DiagnosticStage.read,
        () async {
          Uint8List? originalBytes = fileBytes;
          if (originalBytes == null &&
              filePath != null &&
              filePath.isNotEmpty &&
              readMediaBytes != null) {
            originalBytes = await readMediaBytes!(filePath, fileSizeBytes);
          } else if (originalBytes == null &&
              filePath != null &&
              filePath.isNotEmpty) {
            final lease = await acquireMedia?.call(filePath);
            try {
              final readable = acquireMedia != null
                  ? lease?.path
                  : openMedia == null
                  ? filePath
                  : await openMedia!(filePath);
              if (readable == null) {
                throw StateError('Outbound media source unavailable');
              }
              originalBytes = await readMediaFileBytes(readable);
            } finally {
              await lease?.release();
            }
          }
          if (originalBytes == null) {
            throw StateError('Не удалось прочитать файл');
          }
          return originalBytes;
        },
        sizeRange: sizeRange,
        attachment: attachment,
      );
      AppFileLogger.log(
        '[media] timing stage=outbound_read elapsed_ms=${timing.elapsedMilliseconds}',
        diagnostic: true,
      );
      timing.reset();
      if (isCancelled()) {
        throw const FileTransferCancelledException();
      }

      final payloadBytes = transformPayload == null
          ? originalBytes
          : await diagnostic.trace(
              DiagnosticEventCode.mediaEncrypt,
              DiagnosticComponent.media,
              DiagnosticStage.encrypt,
              () => transformPayload(originalBytes),
              classify: (_) => DiagnosticReason.encryptionFailed,
            );
      AppFileLogger.log(
        '[media] timing stage=outbound_encrypt elapsed_ms=${timing.elapsedMilliseconds}',
        diagnostic: true,
      );
      timing.reset();
      if (isCancelled()) {
        throw const FileTransferCancelledException();
      }
      await updateFileProgress(
        chatPeerId,
        messageId,
        sentBytes: 0,
        totalBytes: fileSizeBytes,
        statusText: RelayTransferStatus.outgoingUploadingRelay,
      );
      logQueue(
        'upload blob start peer=$chatPeerId messageId=$messageId bytes=${payloadBytes.length}',
      );

      void progress({
        required int sentBytes,
        required int totalBytes,
        required String status,
      }) {
        unawaited(
          updateFileProgress(
            chatPeerId,
            messageId,
            sentBytes: sentBytes,
            totalBytes: totalBytes,
            statusText: status,
          ),
        );
      }

      RelayBlobStoreReceipt uploadReceipt;
      uploadReceipt = await diagnostic.trace(
        DiagnosticEventCode.relayUpload,
        DiagnosticComponent.relay,
        DiagnosticStage.upload,
        () async {
          try {
            return await _facade.uploadBlobWithReceipt(
              scopeKind: scopeKind,
              targetId: targetId,
              fileName: fileName,
              mimeType: mimeType,
              bytes: payloadBytes,
              blobId: 'blob:$messageId',
              onProgress: progress,
            );
          } on UnsupportedError {
            final legacyBlobId = await _facade.uploadBlob(
              scopeKind: scopeKind,
              targetId: targetId,
              fileName: fileName,
              mimeType: mimeType,
              bytes: payloadBytes,
              blobId: 'blob:$messageId',
              onProgress: progress,
            );
            return RelayBlobStoreReceipt(
              blobId: legacyBlobId,
              relayServers: const <String>[],
            );
          }
        },
        classify: (error) => error is RelayUnavailableException
            ? DiagnosticReason.relayUnavailable
            : error is RelayWriteException
            ? DiagnosticReason.quorumNotReached
            : classifyDiagnosticError(error),
      );
      if (isCancelled()) {
        throw const FileTransferCancelledException();
      }
      logQueue(
        'upload blob done peer=$chatPeerId messageId=$messageId blobId=${uploadReceipt.blobId}',
      );
      AppFileLogger.log(
        '[media] timing stage=relay_upload elapsed_ms=${timing.elapsedMilliseconds}',
        diagnostic: true,
      );
      return ChatMediaOutboundUploadResult(
        blobId: uploadReceipt.blobId,
        relayServers: uploadReceipt.relayServers,
        originalBytes: originalBytes,
      );
    },
    classify: (error) => error is FileTransferCancelledException
        ? DiagnosticReason.cancelled
        : classifyDiagnosticError(error),
  );

  Future<ChatMediaLocalSaveResult> saveLocalMedia({
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List? fileBytes,
    required String? filePath,
    required String? mimeType,
    required ChatMediaSaveFile saveMediaFile,
    required ChatMediaSaveBytes saveMediaBytes,
    required Future<String?> Function(Message message) ensureThumbnail,
  }) async {
    String? localPath;
    if (filePath != null && filePath.isNotEmpty) {
      localPath = await saveMediaFile(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        sourcePath: filePath,
      );
    } else if (fileBytes != null) {
      localPath = await saveMediaBytes(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        bytes: fileBytes,
      );
    }
    String? thumbnailPath;
    if (localPath != null && localPath.isNotEmpty) {
      try {
        thumbnailPath = await ensureThumbnail(
          Message(
            id: messageId,
            peerId: peerId,
            text: fileName,
            incoming: false,
            timestamp: DateTime.now(),
            kind: MessageKind.file,
            fileName: fileName,
            mimeType: mimeType,
            localFilePath: localPath,
          ),
        );
      } catch (_) {
        AppFileLogger.log('[chat_media] outgoing thumbnail deferred');
      }
    }
    return ChatMediaLocalSaveResult(
      localPath: localPath,
      thumbnailPath: thumbnailPath,
    );
  }
}
