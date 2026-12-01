// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:typed_data';

import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_parts.dart';
import 'package:peerlink/features/chat/application/chat_file_transfer_coordinator.dart';

class ChatFileSendCoordinator {
  static const int maxFileSizeBytes = 1024 * 1024 * 1024;

  const ChatFileSendCoordinator({
    this.commitBeforeEnqueue = false,
    this.cleanupPickedMedia,
    required ChatFileTransferCoordinator fileTransferCoordinator,
    required Future<void> Function(String peerId) ensureChatLoaded,
    required Chat Function(String peerId) ensureChat,
    required String Function() nextLocalMessageId,
    required Future<void> Function(String peerId) persistLoadedChat,
    required String? Function(String chatPeerId, Message? replyTo)
    replySenderLabel,
    required String? Function(Message? replyTo) replyTextPreview,
    required String? Function(Message? replyTo) replyKind,
    required void Function(String message) logQueue,
    required void Function(String peerId) notifyMessageUpdated,
    required void Function() refreshQueuedFileStatuses,
    required Future<void> Function() drainFileQueue,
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
  }) : _fileTransferCoordinator = fileTransferCoordinator,
       _ensureChatLoaded = ensureChatLoaded,
       _ensureChat = ensureChat,
       _nextLocalMessageId = nextLocalMessageId,
       _persistLoadedChat = persistLoadedChat,
       _replySenderLabel = replySenderLabel,
       _replyTextPreview = replyTextPreview,
       _replyKind = replyKind,
       _logQueue = logQueue,
       _notifyMessageUpdated = notifyMessageUpdated,
       _refreshQueuedFileStatuses = refreshQueuedFileStatuses,
       _drainFileQueue = drainFileQueue,
       _saveMediaFile = saveMediaFile,
       _saveMediaBytes = saveMediaBytes,
       _ensureThumbnail = ensureThumbnail;

  final bool commitBeforeEnqueue;
  final Future<void> Function()? cleanupPickedMedia;
  final ChatFileTransferCoordinator _fileTransferCoordinator;
  final Future<void> Function(String peerId) _ensureChatLoaded;
  final Chat Function(String peerId) _ensureChat;
  final String Function() _nextLocalMessageId;
  final Future<void> Function(String peerId) _persistLoadedChat;
  final String? Function(String chatPeerId, Message? replyTo) _replySenderLabel;
  final String? Function(Message? replyTo) _replyTextPreview;
  final String? Function(Message? replyTo) _replyKind;
  final void Function(String message) _logQueue;
  final void Function(String peerId) _notifyMessageUpdated;
  final void Function() _refreshQueuedFileStatuses;
  final Future<void> Function() _drainFileQueue;
  final Future<String> Function({
    required String peerId,
    required String messageId,
    required String fileName,
    required String sourcePath,
  })
  _saveMediaFile;
  final Future<String> Function({
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List bytes,
  })
  _saveMediaBytes;
  final Future<String?> Function(Message message) _ensureThumbnail;

  Future<void> sendFile(
    String peerId, {
    required String fileName,
    Uint8List? fileBytes,
    String? filePath,
    Future<String>? preparingFilePath,
    int? fileSizeBytes,
    String? mimeType,
    Message? replyTo,
  }) async {
    final resolvedSize = fileSizeBytes ?? fileBytes?.length;
    if ((fileBytes == null && filePath == null && preparingFilePath == null) ||
        resolvedSize == null) {
      throw ArgumentError('Either fileBytes or filePath must be provided');
    }

    if (resolvedSize > maxFileSizeBytes) {
      throw StateError('File size exceeds maximum limit of 1 GB');
    }

    await _ensureChatLoaded(peerId);
    final chat = _ensureChat(peerId);

    final messageId = _nextLocalMessageId();
    chat.messages.add(
      Message(
        id: messageId,
        peerId: peerId,
        text: fileName,
        incoming: false,
        timestamp: DateTime.now(),
        kind: MessageKind.file,
        fileName: fileName,
        mimeType: mimeType,
        // Transient source paths are never published or persisted as authority.
        localFilePath: null,
        transferId: messageId,
        fileSizeBytes: resolvedSize,
        transferredBytes: 0,
        sendProgress: 0.02,
        transferStatus: RelayTransferStatus.outgoingPreparing,
        status: MessageStatus.sending,
        replyToMessageId: replyTo?.id,
        replyToSenderPeerId: replyTo?.senderPeerId ?? replyTo?.peerId,
        replyToSenderLabel: _replySenderLabel(peerId, replyTo),
        replyToTextPreview: _replyTextPreview(replyTo),
        replyToKind: _replyKind(replyTo),
      ),
    );
    _notifyMessageUpdated(peerId);
    try {
      filePath = preparingFilePath == null ? filePath : await preparingFilePath;
      // Recording/picker leases remain held until the durable local commit.
      if (commitBeforeEnqueue || (filePath != null && filePath.isNotEmpty)) {
        filePath = filePath?.isNotEmpty == true
            ? await _saveMediaFile(
                peerId: peerId,
                messageId: messageId,
                fileName: fileName,
                sourcePath: filePath!,
              )
            : await _saveMediaBytes(
                peerId: peerId,
                messageId: messageId,
                fileName: fileName,
                bytes: fileBytes!,
              );
        if (filePath.isEmpty) {
          throw StateError('Durable local media commit failed');
        }
        fileBytes = null;
      }
      final index = chat.messages.indexWhere((item) => item.id == messageId);
      if (index < 0) return;
      chat.messages[index] = ChatMessageCopy.copy(
        chat.messages[index],
        localFilePath: filePath,
        transferStatus: RelayTransferStatus.outgoingQueued,
      );
      await _persistLoadedChat(peerId);
    } catch (_) {
      final index = chat.messages.indexWhere((item) => item.id == messageId);
      if (index >= 0) {
        chat.messages[index] = ChatMessageCopy.copy(
          chat.messages[index],
          status: MessageStatus.failed,
          transferStatus: RelayTransferStatus.outgoingSendFailed,
        );
      }
      _notifyMessageUpdated(peerId);
      rethrow;
    }
    _notifyMessageUpdated(peerId);
    _fileTransferCoordinator.enqueue(
      QueuedFileTransfer(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        fileBytes: fileBytes,
        filePath: filePath,
        fileSizeBytes: resolvedSize,
        mimeType: mimeType,
        replyTo: replyTo,
      ),
    );
    _refreshQueuedFileStatuses();
    unawaited(
      _drainFileQueue()
          .then((_) async {
            try {
              await cleanupPickedMedia?.call();
            } catch (_) {
              _logQueue('picker cleanup deferred');
            }
          })
          .catchError((Object _) {
            _logQueue('file queue drain deferred');
          }),
    );
    if (fileBytes != null) {
      unawaited(
        _prepareLocalMediaAndUpdate(
          chat: chat,
          peerId: peerId,
          messageId: messageId,
          fileName: fileName,
          fileBytes: fileBytes,
          filePath: filePath,
          mimeType: mimeType,
        ),
      );
    }
  }

  Future<void> _prepareLocalMediaAndUpdate({
    required Chat chat,
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List? fileBytes,
    required String? filePath,
    required String? mimeType,
  }) async {
    String? localPath;
    try {
      if (filePath != null && filePath.isNotEmpty) {
        localPath = await _saveMediaFile(
          peerId: peerId,
          messageId: messageId,
          fileName: fileName,
          sourcePath: filePath,
        );
      } else if (fileBytes != null) {
        localPath = await _saveMediaBytes(
          peerId: peerId,
          messageId: messageId,
          fileName: fileName,
          bytes: fileBytes,
        );
      }
    } catch (_) {
      localPath = null;
    }

    String? thumbnailPath;
    if (localPath != null && localPath.isNotEmpty) {
      try {
        thumbnailPath = await _ensureThumbnail(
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
        thumbnailPath = null;
      }
    }

    if ((localPath == null || localPath.isEmpty) &&
        (thumbnailPath == null || thumbnailPath.isEmpty)) {
      return;
    }

    final index = chat.messages.indexWhere(
      (message) => message.id == messageId,
    );
    if (index < 0) {
      return;
    }
    final current = chat.messages[index];
    chat.messages[index] = ChatMessageCopy.copy(
      current,
      localFilePath: localPath?.isNotEmpty == true
          ? localPath
          : current.localFilePath,
      thumbnailPath: thumbnailPath?.isNotEmpty == true
          ? thumbnailPath
          : current.thumbnailPath,
    );
    await _persistLoadedChat(peerId);
    _notifyMessageUpdated(peerId);
  }
}
