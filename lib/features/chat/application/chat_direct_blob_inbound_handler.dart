// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';

class ChatDirectBlobInboundHandler {
  const ChatDirectBlobInboundHandler();

  Future<void> handleIncomingDirectBlobRef(
    ChatMessage msg,
    IncomingBlobRefPayload blobRef, {
    required Future<void> Function(String peerId) ensureChatLoaded,
    required Chat Function(String peerId, {String? fallbackName}) ensureChat,
    required Future<void> Function(String peerId) persistLoadedChat,
    required String Function({
      required String peerId,
      required String messageId,
      required String blobId,
      List<String> blobRelayServers,
    })
    directBlobTransferId,
    required void Function(String peerId) notifyMessageUpdated,
    required bool Function(Message message) shouldAutoRestoreIncomingMedia,
    required String incomingRelayFetchStatus,
    required void Function(Message message, {required bool isGroup, bool force})
    restoreMediaInBackground,
    required Future<void> Function(Message message, Chat chat)
    sendDeliveredReceipt,
    required void Function(ChatMessage msg) notifyNewMessage,
    required int Function() unreadMessagesCount,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
  }) async {
    final peerId = msg.peerId;
    final payloadPeerId = blobRef.raw['peerId'] as String? ?? '';
    final messageId = blobRef.messageId.trim().isNotEmpty
        ? blobRef.messageId
        : msg.id;
    final fileName = (blobRef.fileName ?? '').trim();
    final blobId = blobRef.blobId.trim();
    final contentKind = blobRef.contentKind.trim();

    AppFileLogger.log(
      '[chat_media] inbound-direct peerId=$peerId groupId=- '
      'messageId=$messageId blobId=$blobId metadata=redacted '
      'bytes=${blobRef.fileSizeBytes ?? 0} transferStatus=$incomingRelayFetchStatus',
    );

    if (payloadPeerId.isNotEmpty && payloadPeerId != peerId) {
      developer.log(
        '[chat] direct blob ref ignored peer-mismatch payloadPeer=$payloadPeerId actualPeer=$peerId',
        name: 'chat',
      );
      return;
    }
    if (contentKind != 'media' ||
        messageId.isEmpty ||
        fileName.isEmpty ||
        blobId.isEmpty) {
      AppFileLogger.log(
        '[chat_media] inbound-direct-failed peerId=$peerId groupId=- '
        'messageId=$messageId blobId=$blobId metadata=redacted '
        'exception=invalid-blob-ref contentKind=$contentKind',
      );
      return;
    }

    await ensureChatLoaded(peerId);
    final chat = ensureChat(peerId);
    final existingIndex = chat.messages.indexWhere(
      (message) => message.id == messageId,
    );
    if (existingIndex == -1) {
      chat.messages.add(
        Message(
          id: messageId,
          peerId: peerId,
          text: fileName,
          senderPeerId: peerId,
          incoming: true,
          timestamp: msg.sentAt,
          mediaReceivedAt: DateTime.now().toUtc(),
          kind: MessageKind.file,
          fileName: fileName,
          mimeType: blobRef.mimeType,
          transferId: directBlobTransferId(
            peerId: peerId,
            messageId: messageId,
            blobId: blobId,
            blobRelayServers: blobRef.blobRelayServers,
          ),
          fileSizeBytes: blobRef.fileSizeBytes,
          replyToMessageId: msg.replyToMessageId,
          replyToSenderPeerId: msg.replyToSenderPeerId,
          replyToSenderLabel: msg.replyToSenderLabel,
          replyToTextPreview: msg.replyToTextPreview,
          replyToKind: msg.replyToKind,
          transferredBytes: 0,
          transferStatus: incomingRelayFetchStatus,
          status: MessageStatus.sent,
          isRead: false,
        ),
      );
      AppFileLogger.log(
        '[chat_media] inbound-direct-appended peerId=$peerId groupId=- '
        'messageId=$messageId blobId=$blobId '
        'transferId=${chat.messages.last.transferId ?? '-'} metadata=redacted '
        'bytes=${blobRef.fileSizeBytes ?? 0} '
        'localFilePath=${chat.messages.last.localFilePath ?? '-'} '
        'transferStatus=${chat.messages.last.transferStatus ?? '-'}',
      );
      await persistLoadedChat(peerId);
      await sendDeliveredReceipt(chat.messages.last, chat);
      notifyMessageUpdated(peerId);
      restoreMediaInBackground(
        chat.messages.last,
        isGroup: false,
        force: false,
      );
    } else if (shouldAutoRestoreIncomingMedia(chat.messages[existingIndex])) {
      await persistLoadedChat(peerId);
      notifyMessageUpdated(peerId);
      restoreMediaInBackground(
        chat.messages[existingIndex],
        isGroup: false,
        force: false,
      );
    } else {
      await persistLoadedChat(peerId);
      notifyMessageUpdated(peerId);
    }

    notifyNewMessage(
      ChatMessage(
        id: messageId,
        peerId: peerId,
        text: fileName,
        kind: 'file',
        fileName: fileName,
        mimeType: blobRef.mimeType,
      ),
    );
    await AppFileLogger.context
        .trace(
          DiagnosticEventCode.chatNotificationDispatch,
          DiagnosticComponent.chat,
          DiagnosticStage.notification,
          () => showMessageNotification(
            fromPeerId: chat.name,
            message: fileName,
            chatId: peerId,
            messageId: messageId,
            badgeCount: unreadMessagesCount(),
          ),
        )
        .catchError((Object _) {
          // The trace records the sanitized failure; durable delivery stays valid.
        });
  }
}
