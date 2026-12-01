// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../../../core/runtime/app_file_logger.dart';
import '../../../core/runtime/structured_diagnostic.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'package:uuid/uuid.dart';

import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_controller_parts.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_media_outbound_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_outbound_notification_type.dart';

class ChatGroupOutboundHandler {
  const ChatGroupOutboundHandler({
    required ChatRuntimeApi facade,
    required ChatOutboundCodec outboundCodec,
    required ChatMediaOutboundService mediaOutboundService,
  }) : _facade = facade,
       _outboundCodec = outboundCodec,
       _mediaOutboundService = mediaOutboundService;

  final ChatRuntimeApi _facade;
  final ChatOutboundCodec _outboundCodec;
  final ChatMediaOutboundService _mediaOutboundService;

  Future<void> sendMessage(
    Chat groupChat,
    Message message, {
    required Future<String> Function(Chat chat) ensureGroupKey,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List plainBytes,
    })
    encryptGroupBytes,
    required Future<String?> Function({
      required String groupId,
      required String plainText,
    })
    encryptGroupText,
    required List<String> Function(Chat chat) collectGroupRecipients,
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
  }) => AppFileLogger.context.run(() async {
    void terminal(DiagnosticResult result, DiagnosticReason reason) =>
        AppFileLogger.context.event(
          DiagnosticEventCode.chatSend,
          DiagnosticComponent.chat,
          DiagnosticStage.completion,
          result,
          reason: reason,
        );
    AppFileLogger.context.event(
      DiagnosticEventCode.chatSend,
      DiagnosticComponent.chat,
      DiagnosticStage.operation,
      DiagnosticResult.start,
    );
    // Membership control is delivered reliably while a device is offline.  A
    // returning owner must consume that control before deriving recipients;
    // publishing its old local snapshot here would revoke a relay-confirmed
    // administrator change and silently exclude newly added members.
    try {
      await _facade.pollRelay();
    } catch (error) {
      developer.log(
        'group membership refresh before send failed group=${groupChat.peerId} '
        'error=$error',
        name: 'chat',
      );
    }
    if (!groupChat.memberPeerIds.contains(_facade.peerId)) {
      await updateMessageStatusById(
        groupChat.peerId,
        message.id,
        MessageStatus.failed,
      );
      setStatus(
        groupChat.peerId,
        ChatConnectionStatus.error,
        error: 'Вы больше не участник этого чата',
      );
      terminal(DiagnosticResult.failed, DiagnosticReason.groupSenderNotMember);
      return;
    }

    final recipients = collectGroupRecipients(groupChat);
    if (recipients.isEmpty) {
      await updateMessageStatusById(
        groupChat.peerId,
        message.id,
        MessageStatus.failed,
      );
      setStatus(
        groupChat.peerId,
        ChatConnectionStatus.error,
        error: 'Group has no members',
      );
      terminal(DiagnosticResult.failed, DiagnosticReason.invalidConfiguration);
      return;
    }

    setStatus(groupChat.peerId, ChatConnectionStatus.connecting);
    late final ChatSendReceipt receipt;
    int? envelopeKeyVersion;
    try {
      final admittedKey = await AppFileLogger.context.trace(
        DiagnosticEventCode.messageEncrypt,
        DiagnosticComponent.chat,
        DiagnosticStage.admission,
        () => ensureGroupKey(groupChat),
        classify: (_) => DiagnosticReason.groupKeyUnavailable,
      );
      final plainBytes = Uint8List.fromList(utf8.encode(message.text));
      final encryptedBytes = await AppFileLogger.context.trace(
        DiagnosticEventCode.messageEncrypt,
        DiagnosticComponent.chat,
        DiagnosticStage.encrypt,
        () => encryptGroupBytes(
          groupId: groupChat.peerId,
          plainBytes: plainBytes,
        ),
        classify: (_) => DiagnosticReason.encryptionFailed,
        outcome: (bytes) => bytes == null
            ? DiagnosticResult.deferred
            : DiagnosticResult.success,
        reason: (bytes) => bytes == null
            ? DiagnosticReason.groupKeyUnavailable
            : DiagnosticReason.none,
      );
      if (encryptedBytes == null ||
          await ensureGroupKey(groupChat) != admittedKey) {
        throw GroupKeyUnavailableException(groupChat.peerId);
      }
      final blobId = await _facade.uploadBlob(
        scopeKind: RelayBlobScopeKind.group,
        targetId: groupChat.peerId,
        fileName: 'text.txt',
        mimeType: 'text/plain',
        bytes: encryptedBytes,
        blobId: 'blob:${message.id}',
      );
      final blobRefPayload = _outboundCodec.encodeGroupBlobRefPayload(
        groupChat: groupChat,
        messageId: message.id,
        contentKind: 'text',
        textPreview: message.text,
        blobId: blobId,
      );
      final securePayload = await encryptGroupText(
        groupId: groupChat.peerId,
        plainText: blobRefPayload,
      );
      if (securePayload == null ||
          await ensureGroupKey(groupChat) != admittedKey) {
        throw GroupKeyUnavailableException(groupChat.peerId);
      }
      envelopeKeyVersion = _outboundCodec.groupSecureKeyVersionHint(
        securePayload,
        groupId: groupChat.peerId,
      );
      receipt = await _facade.sendPayload(
        groupChat.peerId,
        targetKind: ChatPayloadTargetKind.group,
        recipients: recipients,
        text: securePayload,
        messageId: message.id,
        kind: 'text',
        replyToMessageId: message.replyToMessageId,
        replyToSenderPeerId: message.replyToSenderPeerId,
        replyToSenderLabel: message.replyToSenderLabel,
        replyToTextPreview: message.replyToTextPreview,
        replyToKind: message.replyToKind,
      );
      if (!receipt.sent) {
        throw RelayWriteException(
          receipt.relayWriteReceipt ?? RelayWriteReceipt.empty,
        );
      }
    } on GroupKeyUnavailableException {
      terminal(DiagnosticResult.deferred, DiagnosticReason.groupKeyUnavailable);
      await _requestCurrentGroupKey(
        groupChat: groupChat,
        failedMessageId: message.id,
      );
      await updateMessageStatusById(
        groupChat.peerId,
        message.id,
        MessageStatus.failed,
      );
      setStatus(
        groupChat.peerId,
        ChatConnectionStatus.error,
        error: 'Ожидание актуального ключа группы',
      );
      return;
    } catch (error) {
      await updateMessageStatusById(
        groupChat.peerId,
        message.id,
        MessageStatus.failed,
      );
      setStatus(
        groupChat.peerId,
        ChatConnectionStatus.error,
        error: 'Failed to send group message',
      );
      terminal(DiagnosticResult.failed, classifyDiagnosticError(error));
      await _checkRejectedMembership(groupChat, error);
      return;
    }

    await updateMessageStatusById(
      groupChat.peerId,
      message.id,
      MessageStatus.sent,
    );
    try {
      await _facade.sendGroupPushEvent(
        groupId: groupChat.peerId,
        messageId: message.id,
        recipientUserIds: recipients,
        relayServers: receipt.relayServers,
        notificationType: 'text',
        keyVersion: envelopeKeyVersion,
        relayScopeKind: 'group',
        relayMessageId: message.id,
      );
    } catch (error) {
      developer.log(
        'push event send failed group=${groupChat.peerId} messageId=${message.id} error=$error',
        name: 'chat',
      );
    }
    setStatus(groupChat.peerId, ChatConnectionStatus.connected);
    terminal(DiagnosticResult.success, DiagnosticReason.none);
  });

  Future<void> sendFile(
    Chat groupChat, {
    required String messageId,
    required String fileName,
    Uint8List? fileBytes,
    String? filePath,
    required int fileSizeBytes,
    String? mimeType,
    Message? replyTo,
    required List<String> Function(Chat chat) collectGroupRecipients,
    required Future<String> Function(Chat chat) ensureGroupKey,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List plainBytes,
    })
    encryptGroupBytes,
    required Future<String?> Function({
      required String groupId,
      required String plainText,
    })
    encryptGroupText,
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
    required String Function(Object error, {required String fallback})
    transferStatusForError,
    required void Function(
      String peerId,
      ChatConnectionStatus status, {
      String? error,
    })
    setStatus,
    required void Function(String peerId) notifyMessageUpdated,
  }) => AppFileLogger.context.run(() async {
    AppFileLogger.context.event(
      DiagnosticEventCode.mediaSend,
      DiagnosticComponent.chat,
      DiagnosticStage.operation,
      DiagnosticResult.start,
    );
    try {
      await _facade.pollRelay();
    } catch (error) {
      developer.log(
        'group membership refresh before media send failed group=${groupChat.peerId} '
        'error=$error',
        name: 'chat',
      );
    }
    if (!groupChat.memberPeerIds.contains(_facade.peerId)) {
      await replaceMessage(
        groupChat.peerId,
        messageId,
        (current) => ChatMessageCopy.copy(
          current,
          status: MessageStatus.failed,
          transferStatus: RelayTransferStatus.notGroupMember,
        ),
      );
      setStatus(groupChat.peerId, ChatConnectionStatus.error);
      AppFileLogger.context.event(
        DiagnosticEventCode.mediaSend,
        DiagnosticComponent.chat,
        DiagnosticStage.admission,
        DiagnosticResult.failed,
        reason: DiagnosticReason.groupSenderNotMember,
      );
      return;
    }

    final recipients = collectGroupRecipients(groupChat);
    if (recipients.isEmpty) {
      await replaceMessage(
        groupChat.peerId,
        messageId,
        (current) => ChatMessageCopy.copy(
          current,
          status: MessageStatus.failed,
          transferStatus: RelayTransferStatus.noParticipants,
        ),
      );
      AppFileLogger.context.event(
        DiagnosticEventCode.mediaSend,
        DiagnosticComponent.chat,
        DiagnosticStage.admission,
        DiagnosticResult.failed,
        reason: DiagnosticReason.invalidConfiguration,
      );
      return;
    }

    setStatus(groupChat.peerId, ChatConnectionStatus.connecting);

    var hasFailure = false;
    Object? failureError;
    String? blobId;
    var sendReceipt = ChatSendReceipt.empty;
    int? envelopeKeyVersion;
    try {
      final admittedKey = await AppFileLogger.context.trace(
        DiagnosticEventCode.mediaEncrypt,
        DiagnosticComponent.chat,
        DiagnosticStage.admission,
        () => ensureGroupKey(groupChat),
        classify: (_) => DiagnosticReason.groupKeyUnavailable,
      );
      final upload = await _mediaOutboundService.prepareAndUpload(
        chatPeerId: groupChat.peerId,
        messageId: messageId,
        fileName: fileName,
        fileBytes: fileBytes,
        filePath: filePath,
        fileSizeBytes: fileSizeBytes,
        mimeType: mimeType,
        scopeKind: RelayBlobScopeKind.group,
        targetId: groupChat.peerId,
        updateFileProgress: updateFileProgress,
        logQueue: (message) => developer.log(message, name: 'chat'),
        isCancelled: () => false,
        transformPayload: (plainBytes) async {
          final encryptedBytes = await encryptGroupBytes(
            groupId: groupChat.peerId,
            plainBytes: plainBytes,
          );
          if (encryptedBytes == null ||
              await ensureGroupKey(groupChat) != admittedKey) {
            throw GroupKeyUnavailableException(groupChat.peerId);
          }
          return encryptedBytes;
        },
      );
      final uploadedBlobId = upload.blobId;
      blobId = upload.blobId;
      final blobRefPayload = _outboundCodec.encodeGroupBlobRefPayload(
        groupChat: groupChat,
        messageId: messageId,
        contentKind: 'media',
        fileName: fileName,
        mimeType: mimeType,
        fileSizeBytes: fileSizeBytes,
        blobId: uploadedBlobId,
        blobRelayServers: upload.relayServers,
      );
      final securePayload = await encryptGroupText(
        groupId: groupChat.peerId,
        plainText: blobRefPayload,
      );
      if (securePayload == null ||
          await ensureGroupKey(groupChat) != admittedKey) {
        throw GroupKeyUnavailableException(groupChat.peerId);
      }
      final payload = securePayload;
      envelopeKeyVersion = _outboundCodec.groupSecureKeyVersionHint(
        payload,
        groupId: groupChat.peerId,
      );
      await rememberOutgoingRelayMediaState(
        OutgoingRelayMediaState(
          peerId: groupChat.peerId,
          messageId: messageId,
          targetKind: OutgoingRelayMediaTargetKind.group,
          blobId: uploadedBlobId,
          payloadText: payload,
          recipients: recipients,
          localFilePath: filePath,
          replyToMessageId: replyTo?.id,
          replyToSenderPeerId: replyTo?.senderPeerId ?? replyTo?.peerId,
          replyToSenderLabel: replySenderLabel(groupChat.peerId, replyTo),
          replyToTextPreview: replyTextPreview(replyTo),
          replyToKind: replyKind(replyTo),
        ),
      );
      sendReceipt = await _facade.sendPayload(
        groupChat.peerId,
        targetKind: ChatPayloadTargetKind.group,
        recipients: recipients,
        text: payload,
        messageId: messageId,
        kind: 'text',
        replyToMessageId: replyTo?.id,
        replyToSenderPeerId: replyTo?.senderPeerId ?? replyTo?.peerId,
        replyToSenderLabel: replySenderLabel(groupChat.peerId, replyTo),
        replyToTextPreview: replyTextPreview(replyTo),
        replyToKind: replyKind(replyTo),
      );
      if (!sendReceipt.sent) {
        throw RelayWriteException(
          sendReceipt.relayWriteReceipt ?? RelayWriteReceipt.empty,
        );
      }
      await forgetOutgoingRelayMediaState(groupChat.peerId, messageId);
      await updateFileProgress(
        groupChat.peerId,
        messageId,
        sentBytes: fileSizeBytes,
        totalBytes: fileSizeBytes,
        statusText: RelayTransferStatus.outgoingSent,
      );
    } on GroupKeyUnavailableException {
      await _requestCurrentGroupKey(
        groupChat: groupChat,
        failedMessageId: messageId,
      );
      hasFailure = true;
      failureError = const GroupKeyUnavailableException('');
    } catch (error) {
      hasFailure = true;
      failureError = error;
      if (error is RelayGroupMembershipRejected) {
        await forgetOutgoingRelayMediaState(groupChat.peerId, messageId);
        await _checkRejectedMembership(groupChat, error);
      }
    }

    final local = await _mediaOutboundService.saveLocalMedia(
      peerId: groupChat.peerId,
      messageId: messageId,
      fileName: fileName,
      fileBytes: fileBytes,
      filePath: filePath,
      mimeType: mimeType,
      saveMediaFile: saveMediaFile,
      saveMediaBytes: saveMediaBytes,
      ensureThumbnail: ensureThumbnail,
    );

    await replaceMessage(
      groupChat.peerId,
      messageId,
      (current) => ChatMessageCopy.copy(
        current,
        transferId: blobId != null
            ? _outboundCodec.groupBlobTransferId(
                groupId: groupChat.peerId,
                messageId: messageId,
                blobId: blobId,
              )
            : _outboundCodec.groupFileTransferId(
                groupId: groupChat.peerId,
                messageId: messageId,
              ),
        localFilePath: (local.localPath != null && local.localPath!.isNotEmpty)
            ? local.localPath
            : current.localFilePath,
        thumbnailPath: local.thumbnailPath ?? current.thumbnailPath,
        fileDataBase64: null,
        transferredBytes: hasFailure ? current.transferredBytes : null,
        sendProgress: hasFailure ? current.sendProgress : null,
        transferStatus: hasFailure
            ? transferStatusForError(
                failureError ?? StateError('group media send failed'),
                fallback: RelayTransferStatus.outgoingSendFailed,
              )
            : null,
        status: hasFailure
            ? (failureError is RelayUnavailableException
                  ? MessageStatus.sending
                  : MessageStatus.failed)
            : MessageStatus.sent,
      ),
    );
    clearProgressUpdate(groupChat.peerId, messageId);

    setStatus(
      groupChat.peerId,
      hasFailure ? ChatConnectionStatus.error : ChatConnectionStatus.connected,
      error: hasFailure ? 'Failed to send group media' : null,
    );
    if (!hasFailure) {
      try {
        await _facade.sendGroupPushEvent(
          groupId: groupChat.peerId,
          messageId: messageId,
          recipientUserIds: recipients,
          relayServers: sendReceipt.relayServers,
          notificationType: chatNotificationTypeForFile(
            fileName: fileName,
            mimeType: mimeType,
          ),
          keyVersion: envelopeKeyVersion,
          relayScopeKind: 'group',
          relayBlobId: blobId,
          relayMessageId: messageId,
        );
      } catch (error) {
        developer.log(
          'push event send failed group=${groupChat.peerId} '
          'messageId=$messageId error=$error',
          name: 'chat',
        );
      }
    }
    notifyMessageUpdated(groupChat.peerId);
    AppFileLogger.context.event(
      DiagnosticEventCode.mediaSend,
      DiagnosticComponent.chat,
      DiagnosticStage.completion,
      !hasFailure
          ? DiagnosticResult.success
          : failureError is GroupKeyUnavailableException ||
                failureError is RelayUnavailableException
          ? DiagnosticResult.deferred
          : DiagnosticResult.failed,
      reason: !hasFailure
          ? DiagnosticReason.none
          : failureError is GroupKeyUnavailableException
          ? DiagnosticReason.groupKeyUnavailable
          : failureError is RelayUnavailableException
          ? DiagnosticReason.relayUnavailable
          : failureError != null
          ? classifyDiagnosticError(failureError)
          : DiagnosticReason.retryRequired,
      retryable:
          failureError is GroupKeyUnavailableException ||
          failureError is RelayUnavailableException,
    );
  });

  Future<void> _checkRejectedMembership(Chat chat, Object error) async {
    final owner = chat.ownerPeerId;
    if (error is! RelayGroupMembershipRejected ||
        error.diagnosticReason != DiagnosticReason.groupSenderNotMember ||
        owner == null ||
        owner.isEmpty ||
        owner == _facade.peerId ||
        !chat.memberPeerIds.contains(_facade.peerId)) {
      return;
    }
    final now = DateTime.now();
    final pending = chat.membershipCheck;
    if (pending != null &&
        identical(pending.members, chat.memberPeerIds) &&
        now.isBefore(pending.expires)) {
      return;
    }
    final nonce = const Uuid().v4();
    chat.membershipCheck = (
      nonce: nonce,
      members: chat.memberPeerIds,
      expires: now.add(const Duration(minutes: 5)),
    );
    try {
      await AppFileLogger.context.trace(
        DiagnosticEventCode.chatSend,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        () => _facade.sendControlMessage(
          owner,
          kind: 'groupMembers',
          text: ChatOutboundCodec.encodeMembershipCheck(
            groupId: chat.peerId,
            ownerPeerId: owner,
            nonce: nonce,
            absent: false,
          ),
        ),
        checkpoint: DiagnosticCheckpoint.chatControlGroupMembers,
      );
    } catch (_) {
      if (chat.membershipCheck?.nonce == nonce) chat.membershipCheck = null;
    }
  }

  Future<void> _requestCurrentGroupKey({
    required Chat groupChat,
    required String failedMessageId,
  }) async {
    final ownerPeerId = (groupChat.ownerPeerId ?? '').trim();
    if (ownerPeerId.isEmpty || ownerPeerId == _facade.peerId) return;
    try {
      await _facade.sendControlMessage(
        ownerPeerId,
        kind: 'groupKeyRequest',
        text: _outboundCodec.encodeGroupKeyRequestPayload(
          groupId: groupChat.peerId,
          ownerPeerId: ownerPeerId,
          failedMessageId: failedMessageId,
        ),
      );
    } catch (error) {
      developer.log(
        'group key request failed group=${groupChat.peerId} owner=$ownerPeerId error=$error',
        name: 'chat',
      );
    }
  }
}
