// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:typed_data';

import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;
import '../../../core/runtime/diagnostic_privacy.dart';
import '../../../core/runtime/app_file_logger.dart';
import '../../../core/runtime/structured_diagnostic.dart';

import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_controller_parts.dart';
import 'package:peerlink/features/chat/application/chat_direct_media_crypto_service.dart';
import 'package:peerlink/features/chat/application/chat_media_outbound_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_outbound_notification_type.dart';

class ChatDirectOutboundHandler {
  const ChatDirectOutboundHandler({
    required ChatRuntimeApi facade,
    required ChatOutboundCodec outboundCodec,
    required ChatMediaOutboundService mediaOutboundService,
    required ChatDirectMediaCryptoService directMediaCryptoService,
  }) : _facade = facade,
       _outboundCodec = outboundCodec,
       _mediaOutboundService = mediaOutboundService,
       _directMediaCryptoService = directMediaCryptoService;

  final ChatRuntimeApi _facade;
  final ChatOutboundCodec _outboundCodec;
  final ChatMediaOutboundService _mediaOutboundService;
  final ChatDirectMediaCryptoService _directMediaCryptoService;

  Future<void> sendMessage(
    String peerId,
    Message message, {
    required Future<void> Function(
      String peerId,
      String messageId,
      MessageStatus status,
    )
    updateMessageStatusById,
    required void Function(
      String peerId,
      ChatConnectionStatus status, {
      String? error,
    })
    setStatus,
  }) async {
    setStatus(peerId, ChatConnectionStatus.connecting);
    try {
      final receipt = await _facade.sendPayload(
        peerId,
        text: message.text,
        messageId: message.id,
        replyToMessageId: message.replyToMessageId,
        replyToSenderPeerId: message.replyToSenderPeerId,
        replyToSenderLabel: message.replyToSenderLabel,
        replyToTextPreview: message.replyToTextPreview,
        replyToKind: message.replyToKind,
      );
      if (!receipt.sent) {
        throw RelayUnavailableException(
          details: RelayUnavailableException.unavailable,
        );
      }
      try {
        await _facade.sendDirectPushEvent(
          directPeerId: peerId,
          messageId: message.id,
          relayServers: receipt.relayServers,
          notificationType: 'text',
          relayScopeKind: 'direct',
          relayMessageId: message.id,
        );
      } catch (error) {
        developer.log(
          'push event send failed direct=$peerId messageId=${message.id} error=$error',
          name: 'chat',
        );
      }
      await updateMessageStatusById(peerId, message.id, MessageStatus.sent);
      setStatus(peerId, ChatConnectionStatus.connected);
    } catch (e) {
      await updateMessageStatusById(peerId, message.id, MessageStatus.failed);
      setStatus(peerId, ChatConnectionStatus.error, error: e.toString());
    }
  }

  Future<void> sendFile(
    String peerId, {
    required String messageId,
    required String fileName,
    Uint8List? fileBytes,
    String? filePath,
    required int fileSizeBytes,
    String? mimeType,
    Message? replyTo,
    required String? Function(String chatPeerId, Message? replyTo)
    replySenderLabel,
    required String? Function(Message? replyTo) replyTextPreview,
    required String? Function(Message? replyTo) replyKind,
    required Future<void> Function(
      String peerId,
      String messageId, {
      required int sentBytes,
      required int? totalBytes,
      required String statusText,
    })
    updateFileProgress,
    required void Function(String message) logQueue,
    required void Function(
      String peerId,
      ChatConnectionStatus status, {
      String? error,
    })
    setStatus,
    required Future<void> Function(OutgoingRelayMediaState state)
    rememberOutgoingRelayMediaState,
    required Future<void> Function(String peerId, String messageId)
    forgetOutgoingRelayMediaState,
    required Future<void> Function(
      String peerId,
      String messageId,
      Message Function(Message current) transform,
    )
    replaceMessage,
    required void Function(String peerId, String messageId) clearProgressUpdate,
    required bool Function(String messageId) isTransferCancelled,
    required bool Function(String messageId) removeCancelledTransfer,
    required Future<String> Function({
      required String peerId,
      required String messageId,
      required String fileName,
      required String sourcePath,
    })
    saveMediaFile,
    required Future<String> Function({
      required String peerId,
      required String messageId,
      required String fileName,
      required Uint8List bytes,
    })
    saveMediaBytes,
    required Future<String?> Function(Message message) ensureThumbnail,
    required Future<void> Function(String peerId, String messageId)
    removeMessageWithMediaCleanup,
    required Chat? Function(String peerId) findChat,
    required int Function() unreadMessagesCount,
    required void Function(int count) setBadgeCount,
    required void Function(String peerId) notifyMessageUpdated,
    required String Function(Object error, {required String fallback})
    transferStatusForError,
  }) => AppFileLogger.context.run(() async {
    final diagnostic = AppFileLogger.context;
    final elapsed = Stopwatch()..start();
    diagnostic.event(
      DiagnosticEventCode.mediaSend,
      DiagnosticComponent.chat,
      DiagnosticStage.operation,
      DiagnosticResult.start,
    );
    setStatus(peerId, ChatConnectionStatus.connecting);
    var stage = 'local';
    try {
      // Local persistence must succeed before network delivery. A subsequent
      // local/decoder failure must not turn a delivered upload into "failed".
      final local = await _mediaOutboundService.saveLocalMedia(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        fileBytes: fileBytes,
        filePath: filePath,
        mimeType: mimeType,
        saveMediaFile: saveMediaFile,
        saveMediaBytes: saveMediaBytes,
        ensureThumbnail: (_) async => null,
      );
      diagnostic.event(
        DiagnosticEventCode.mediaImport,
        DiagnosticComponent.storage,
        DiagnosticStage.persist,
        DiagnosticResult.success,
      );
      stage = 'upload';
      final upload = await _mediaOutboundService.prepareAndUpload(
        chatPeerId: peerId,
        messageId: messageId,
        fileName: fileName,
        fileBytes: fileBytes,
        filePath: filePath,
        fileSizeBytes: fileSizeBytes,
        mimeType: mimeType,
        scopeKind: RelayBlobScopeKind.direct,
        targetId: peerId,
        updateFileProgress: updateFileProgress,
        logQueue: logQueue,
        isCancelled: () => isTransferCancelled(messageId),
        transformPayload: (plainBytes) {
          return _directMediaCryptoService.encryptForPeer(
            peerId: peerId,
            plainBytes: plainBytes,
          );
        },
      );
      final blobId = upload.blobId;
      stage = 'reference';

      final blobRefPayload = _outboundCodec.encodeDirectBlobRefPayload(
        peerId: peerId,
        messageId: messageId,
        contentKind: 'media',
        fileName: fileName,
        mimeType: mimeType,
        fileSizeBytes: fileSizeBytes,
        blobId: blobId,
        blobRelayServers: upload.relayServers,
      );
      await rememberOutgoingRelayMediaState(
        OutgoingRelayMediaState(
          peerId: peerId,
          messageId: messageId,
          targetKind: OutgoingRelayMediaTargetKind.direct,
          blobId: blobId,
          payloadText: blobRefPayload,
          recipients: null,
          localFilePath: filePath,
          replyToMessageId: replyTo?.id,
          replyToSenderPeerId: replyTo?.senderPeerId ?? replyTo?.peerId,
          replyToSenderLabel: replySenderLabel(peerId, replyTo),
          replyToTextPreview: replyTextPreview(replyTo),
          replyToKind: replyKind(replyTo),
        ),
      );
      final sendReceipt = await _facade.sendPayload(
        peerId,
        text: blobRefPayload,
        messageId: messageId,
        replyToMessageId: replyTo?.id,
        replyToSenderPeerId: replyTo?.senderPeerId ?? replyTo?.peerId,
        replyToSenderLabel: replySenderLabel(peerId, replyTo),
        replyToTextPreview: replyTextPreview(replyTo),
        replyToKind: replyKind(replyTo),
      );
      if (!sendReceipt.sent) {
        throw RelayUnavailableException(
          details: RelayUnavailableException.unavailable,
        );
      }
      stage = 'sent_commit';
      diagnostic.event(
        DiagnosticEventCode.messageReferenceCommit,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        DiagnosticResult.success,
      );
      logQueue('send ref done peer=$peerId messageId=$messageId');

      await replaceMessage(
        peerId,
        messageId,
        (current) => ChatMessageCopy.copy(
          current,
          transferId: _outboundCodec.directBlobTransferId(
            peerId: peerId,
            messageId: messageId,
            blobId: blobId,
          ),
          transferredBytes: null,
          sendProgress: null,
          transferStatus: null,
          localFilePath:
              (local.localPath != null && local.localPath!.isNotEmpty)
              ? local.localPath
              : current.localFilePath,
          thumbnailPath: local.thumbnailPath ?? current.thumbnailPath,
          fileDataBase64: null,
          status: MessageStatus.sent,
          receiptStatus: MessageReceiptStatus.sent,
        ),
      );
      clearProgressUpdate(peerId, messageId);
      diagnostic.event(
        DiagnosticEventCode.messageReferenceCommit,
        DiagnosticComponent.storage,
        DiagnosticStage.persist,
        DiagnosticResult.success,
      );
      try {
        await forgetOutgoingRelayMediaState(peerId, messageId);
      } catch (_) {
        logQueue('sent media recovery cleanup deferred');
      }
      // Thumbnail generation is optional presentation, after the sent commit.
      if (local.localPath?.isNotEmpty == true) {
        try {
          final thumbnail = await ensureThumbnail(
            Message(
              id: messageId,
              peerId: peerId,
              text: fileName,
              incoming: false,
              timestamp: DateTime.now(),
              kind: MessageKind.file,
              fileName: fileName,
              mimeType: mimeType,
              localFilePath: local.localPath,
            ),
          );
          if (thumbnail != null) {
            await replaceMessage(
              peerId,
              messageId,
              (current) =>
                  ChatMessageCopy.copy(current, thumbnailPath: thumbnail),
            );
          }
        } catch (_) {
          logQueue('outgoing thumbnail deferred');
        }
      }
      try {
        await _facade.sendDirectPushEvent(
          directPeerId: peerId,
          messageId: messageId,
          relayServers: sendReceipt.relayServers,
          notificationType: chatNotificationTypeForFile(
            fileName: fileName,
            mimeType: mimeType,
          ),
          relayScopeKind: 'direct',
          relayBlobId: blobId,
          relayMessageId: messageId,
        );
      } catch (error) {
        developer.log(
          'push event send failed direct=$peerId messageId=$messageId error=$error',
          name: 'chat',
        );
      }

      if (removeCancelledTransfer(messageId)) {
        final chat = findChat(peerId);
        if (chat != null && chat.messagesLoaded) {
          Message? message;
          for (final m in chat.messages) {
            if (m.id == messageId) {
              message = m;
              break;
            }
          }
          if (message != null && (message.transferredBytes ?? 0) == 0) {
            await removeMessageWithMediaCleanup(peerId, messageId);
            setStatus(peerId, ChatConnectionStatus.connected);
            setBadgeCount(unreadMessagesCount());
            notifyMessageUpdated(peerId);
            return;
          }
        }
      }

      setStatus(peerId, ChatConnectionStatus.connected);
      setBadgeCount(unreadMessagesCount());
      notifyMessageUpdated(peerId);
      diagnostic.event(
        DiagnosticEventCode.mediaSend,
        DiagnosticComponent.chat,
        DiagnosticStage.completion,
        DiagnosticResult.success,
        elapsed: elapsed.elapsed,
      );
    } catch (e) {
      diagnostic.event(
        DiagnosticEventCode.mediaSend,
        DiagnosticComponent.chat,
        switch (stage) {
          'local' || 'sent_commit' => DiagnosticStage.persist,
          'upload' => DiagnosticStage.upload,
          _ => DiagnosticStage.dispatch,
        },
        e is FileTransferCancelledException
            ? DiagnosticResult.cancelled
            : e is RelayUnavailableException
            ? DiagnosticResult.deferred
            : DiagnosticResult.failed,
        reason: e is FileTransferCancelledException
            ? DiagnosticReason.cancelled
            : e is RelayUnavailableException
            ? DiagnosticReason.relayUnavailable
            : classifyDiagnosticError(e),
        elapsed: elapsed.elapsed,
        retryable: e is RelayUnavailableException,
      );
      AppFileLogger.log(
        '[chat_media] outgoing failure stage=$stage type=${mediaFailureDiagnosticType(e)}',
        name: 'chat',
        level: 900,
      );
      logQueue('failed peer=$peerId messageId=$messageId error=$e');
      final wasCancelled = removeCancelledTransfer(messageId);
      if (wasCancelled) {
        await forgetOutgoingRelayMediaState(peerId, messageId);
        setStatus(peerId, ChatConnectionStatus.connected);
        notifyMessageUpdated(peerId);
        return;
      }

      await replaceMessage(
        peerId,
        messageId,
        (current) => ChatMessageCopy.copy(
          current,
          transferredBytes: 0,
          sendProgress: 0.0,
          transferStatus: transferStatusForError(
            e,
            fallback: RelayTransferStatus.outgoingSendFailed,
          ),
          status: e is RelayUnavailableException
              ? MessageStatus.sending
              : MessageStatus.failed,
        ),
      );
      clearProgressUpdate(peerId, messageId);
      setStatus(peerId, ChatConnectionStatus.error, error: e.toString());
      notifyMessageUpdated(peerId);
    }
  });
}
