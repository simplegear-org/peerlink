// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_parts.dart';
import 'package:peerlink/features/chat/application/chat_controller_media.dart';
import 'package:peerlink/features/chat/application/chat_file_transfer_coordinator.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';

class ChatHistoryLoadCoordinator {
  ChatHistoryLoadCoordinator({
    required StorageService storage,
    required GroupKeyService groupKeyService,
    required ChatRepository chatRepository,
    required ChatSummaryStore chatSummaryStore,
    required ChatSummaryService chatSummaryService,
    required ChatFileTransferCoordinator fileTransferCoordinator,
    required Map<String, Chat> chats,
    required Chat Function(String peerId) ensureChat,
    required String Function(String peerId, {String? fallback}) contactNameFor,
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<void> Function(Message? message)
    deleteManagedMediaForMessage,
    required void Function() syncBadgeCount,
    required void Function(String peerId) notifyMessageUpdated,
    required Future<void> Function(Chat chat, {required String reason})
    resumeInterruptedIncomingMediaForChat,
    required Future<void> Function({required String reason})
    resumePendingOutgoingRelayMedia,
    required Future<String?> Function(Message message) ensureThumbnail,
  }) : _storage = storage,
       _groupKeyService = groupKeyService,
       _chatRepository = chatRepository,
       _chatSummaryStore = chatSummaryStore,
       _chatSummaryService = chatSummaryService,
       _fileTransferCoordinator = fileTransferCoordinator,
       _chats = chats,
       _ensureChat = ensureChat,
       _contactNameFor = contactNameFor,
       _persistChatSummary = persistChatSummary,
       _deleteManagedMediaForMessage = deleteManagedMediaForMessage,
       _syncBadgeCount = syncBadgeCount,
       _notifyMessageUpdated = notifyMessageUpdated,
       _resumeInterruptedIncomingMediaForChat =
           resumeInterruptedIncomingMediaForChat,
       _resumePendingOutgoingRelayMedia = resumePendingOutgoingRelayMedia,
       _ensureThumbnail = ensureThumbnail;

  static const int initialLoadLimit = 50;
  static const int paginationLimit = 50;
  static const int _externalHistoryLimit = 200;
  static const int _maxThumbnailBackfillQueue = 120;
  static const int _maxConcurrentThumbnailBackfills = 1;

  final StorageService _storage;
  final GroupKeyService _groupKeyService;
  final ChatRepository _chatRepository;
  final ChatSummaryStore _chatSummaryStore;
  final ChatSummaryService _chatSummaryService;
  final ChatFileTransferCoordinator _fileTransferCoordinator;
  final Map<String, Chat> _chats;
  final Chat Function(String peerId) _ensureChat;
  final String Function(String peerId, {String? fallback}) _contactNameFor;
  final Future<void> Function(Chat chat) _persistChatSummary;
  final Future<void> Function(Message? message) _deleteManagedMediaForMessage;
  final void Function() _syncBadgeCount;
  final void Function(String peerId) _notifyMessageUpdated;
  final Future<void> Function(Chat chat, {required String reason})
  _resumeInterruptedIncomingMediaForChat;
  final Future<void> Function({required String reason})
  _resumePendingOutgoingRelayMedia;
  final Future<String?> Function(Message message) _ensureThumbnail;
  final Queue<_ThumbnailBackfillItem> _thumbnailBackfillQueue =
      Queue<_ThumbnailBackfillItem>();
  final Set<String> _queuedThumbnailBackfills = <String>{};
  int _activeThumbnailBackfills = 0;
  bool _externalReadsAllowed = true;
  int _externalReadGeneration = 0;
  Future<void> _reconcileQueue = Future.value();
  final Map<(String?, int), Future<void>> _reconciliations = {};

  Future<void> initializeGroupKeys() => _groupKeyService.initialize();

  Future<void> loadChats() async {
    _chatSummaryService.loadGroupMetaFromSettings();
    final summaries = await _chatSummaryStore.loadAll();
    var selfRemoved = 0;
    var selfRetained = 0;
    final localPeerId =
        _chatSummaryService.localPeerIdProvider?.call().trim() ?? '';
    for (final raw in summaries) {
      // Apply metadata before classifying direct vs group; no Account ID compare.
      final Chat candidate;
      try {
        candidate = Chat.fromJson(Map<String, dynamic>.from(raw));
        _chatSummaryService.applyGroupMeta(candidate);
      } catch (_) {
        developer.log(
          '[chat] invalid persisted summary retained',
          name: 'chat',
        );
        continue;
      }
      if (!candidate.isGroup &&
          localPeerId.isNotEmpty &&
          candidate.peerId.trim() == localPeerId) {
        final store = _chatSummaryStore;
        final removed =
            candidate.lastMessage == null &&
            candidate.unreadCount == 0 &&
            candidate.memberPeerIds.isEmpty &&
            candidate.adminPeerIds.isEmpty &&
            candidate.ownerPeerId == null &&
            candidate.avatarPath == null &&
            store is SelfDirectSummaryRepair &&
            await (store as SelfDirectSummaryRepair)
                .deleteEmptySelfDirectSummary(localPeerId);
        if (removed) {
          selfRemoved++;
        } else {
          selfRetained++;
        }
        // Ambiguous records remain durable but cannot be opened as self-direct.
        continue;
      }
      try {
        final chat = candidate;
        if (_chatSummaryService.isGroupDeleted(chat.peerId)) {
          await _storage.deletePeerMediaDirectory(chat.peerId);
          await _chatSummaryStore.delete(chat.peerId);
          await _storage.deleteChatMessages(chat.peerId);
          continue;
        }
        _chatSummaryService.applyGroupMeta(chat);
        await _chatSummaryService.restoreOwnDelegation(chat);
        if (!chat.isGroup && Chat.isGroupLikePeerId(chat.peerId)) {
          chat.isGroup = true;
        }
        chat.messagesLoaded = false;
        chat.name = _contactNameFor(chat.peerId, fallback: chat.name);
        _chats[chat.peerId] = chat;
      } catch (_) {
        // Ignore invalid persisted chat entries.
      }
    }
    if (selfRemoved + selfRetained > 0) {
      developer.log(
        '[chat] self-direct repair removed=$selfRemoved retained=$selfRetained',
        name: 'chat',
      );
    }
    await runGroupKeyGc();
    _syncBadgeCount();
    _notifyMessageUpdated('');
    unawaited(_resumePendingOutgoingRelayMedia(reason: 'startup'));
  }

  void setExternalReadsAllowed(bool allowed) {
    if (allowed == _externalReadsAllowed) return;
    _externalReadsAllowed = allowed;
    _externalReadGeneration++;
  }

  /// Projects summaries and missing open-group messages from durable storage.
  Future<void> reconcileExternalSummaries({String? groupId}) {
    if (!_externalReadsAllowed) return Future.value();
    final generation = _externalReadGeneration;
    final scope = (groupId, generation);
    return _reconciliations.putIfAbsent(scope, () {
      bool current() => generation == _externalReadGeneration;
      final next = _reconcileQueue.then((_) => _reconcile(groupId, current));
      _reconcileQueue = next.then<void>(
        (_) {},
        onError: (Object _) {
          // The initiating caller observes the classified failure.
        },
      );
      return next.whenComplete(() {
        _reconciliations.remove(scope);
      });
    });
  }

  Future<void> _reconcile(
    String? groupId,
    bool Function() currentGeneration,
  ) async {
    if (!currentGeneration()) return;
    if (groupId != null) {
      final group = _chats[groupId];
      if (group == null || !group.isGroup || !group.messagesLoaded) return;
    }
    final diagnostic = AppFileLogger.context.child();
    diagnostic.event(
      DiagnosticEventCode.chatSummaryReconcile,
      DiagnosticComponent.chat,
      DiagnosticStage.read,
      DiagnosticResult.start,
    );
    try {
      final rows = groupId == null
          ? await _chatSummaryStore.loadAll()
          : [?(await _chatSummaryStore.get(groupId))];
      void check() {
        if (!currentGeneration()) throw const _ReconciliationInterrupted();
      }

      check();
      final fresh = <String, Chat>{};
      final changedFeeds = <String>[];
      final localPeerId =
          _chatSummaryService.localPeerIdProvider?.call().trim() ?? '';
      for (final row in rows) {
        final Chat candidate;
        try {
          candidate = Chat.fromJson(Map<String, dynamic>.from(row));
        } catch (_) {
          // Invalid persisted records cannot replace live state.
          continue;
        }
        if (!candidate.isGroup && candidate.peerId == localPeerId) {
          continue;
        }
        if (_chatSummaryService.isGroupDeleted(candidate.peerId)) {
          continue;
        }
        fresh[candidate.peerId] = candidate;
      }
      for (final entry in fresh.entries) {
        final current = _chats[entry.key];
        final candidate = entry.value;
        if (current == null) {
          _chatSummaryService.applyGroupMeta(candidate);
          candidate.name = _contactNameFor(
            candidate.peerId,
            fallback: candidate.name,
          );
          _chats[entry.key] = candidate;
        } else {
          final previousUnread = current.unreadCount;
          final previousPreview = current.previewMessage;
          if (current.isGroup &&
              current.messagesLoaded &&
              (previousUnread != candidate.unreadCount ||
                  current.messages.lastOrNull?.id !=
                      candidate.previewMessage?.id)) {
            try {
              final added = await diagnostic.trace(
                DiagnosticEventCode.chatSummaryReconcile,
                DiagnosticComponent.chat,
                DiagnosticStage.read,
                () => _mergeOpenGroupHistory(current, check),
                checkpoint: DiagnosticCheckpoint.chatOpenHistoryReconcile,
              );
              if (added) changedFeeds.add(current.peerId);
            } catch (_) {
              check();
              if (groupId != null) rethrow;
              // The failed group keeps its current window until the next sync.
              continue;
            }
          }
          if (!identical(_chats[entry.key], current)) continue;
          if (current.unreadCount == previousUnread) {
            current.unreadCount = candidate.unreadCount;
          }
          if (identical(current.previewMessage, previousPreview)) {
            current.previewMessage = candidate.previewMessage;
          }
        }
      }
      if (groupId == null) {
        _notifyMessageUpdated('');
        for (final peerId in changedFeeds) {
          _notifyMessageUpdated(peerId);
        }
      } else if (fresh.containsKey(groupId)) {
        _notifyMessageUpdated(groupId);
      }
      diagnostic.event(
        DiagnosticEventCode.chatSummaryReconcile,
        DiagnosticComponent.chat,
        DiagnosticStage.read,
        DiagnosticResult.success,
      );
    } on _ReconciliationInterrupted {
      diagnostic.event(
        DiagnosticEventCode.chatSummaryReconcile,
        DiagnosticComponent.chat,
        DiagnosticStage.read,
        DiagnosticResult.cancelled,
        reason: DiagnosticReason.cancelled,
      );
    } catch (_) {
      diagnostic.event(
        DiagnosticEventCode.chatSummaryReconcile,
        DiagnosticComponent.chat,
        DiagnosticStage.read,
        DiagnosticResult.failed,
        reason: DiagnosticReason.storageUnavailable,
      );
      rethrow;
    }
  }

  Future<bool> _mergeOpenGroupHistory(Chat chat, void Function() check) async {
    final loaded = chat.messages;
    final loadedIds = loaded.map((message) => message.id).toSet();
    final oldest = loaded.firstOrNull;
    final offset = oldest == null
        ? null
        : await _chatRepository.messageOffsetFromNewest(chat.peerId, oldest.id);
    check();
    final needed = max(
      loadedIds.length,
      offset == null ? initialLoadLimit : offset + 1,
    );
    final limit = min(needed, _externalHistoryLimit);
    var start = 0;
    if (needed > limit && loaded.isNotEmpty) {
      final newest = await _chatRepository.messageOffsetFromNewest(
        chat.peerId,
        loaded.last.id,
      );
      check();
      start = max(0, (newest ?? 0) - limit + 1);
    }
    final stored = await _chatRepository.readOlderMessages(
      chat.peerId,
      start,
      limit + 1,
    );
    check();
    if (!identical(_chats[chat.peerId], chat) ||
        !chat.messagesLoaded ||
        !identical(chat.messages, loaded)) {
      return false;
    }

    // Preserve foreground edits and rows removed while the read was pending.
    final knownIds = {...loadedIds, ...loaded.map((message) => message.id)};
    final hasOlder = stored.length > limit;
    final missing = stored
        .skip(hasOlder ? 1 : 0)
        .where((message) => knownIds.add(message.id));
    final additions = missing.toList();
    if (additions.isEmpty) return false;
    if (hasOlder) chat.hasMoreMessages = true;

    final merged = <Message>[];
    var next = 0;
    for (final message in loaded) {
      while (next < additions.length &&
          additions[next].timestamp.isBefore(message.timestamp)) {
        merged.add(additions[next++]);
      }
      merged.add(message);
    }
    merged.addAll(additions.skip(next));
    loaded
      ..clear()
      ..addAll(merged);
    return true;
  }

  Future<void> ensureChatLoaded(String peerId) async {
    final chat = _ensureChat(peerId);
    if (chat.messagesLoaded) {
      return;
    }

    final stored = await _chatRepository.loadInitialMessages(
      peerId,
      initialLoadLimit,
    );
    await processLoadedMessages(peerId, stored);

    chat.messages = stored;
    chat.messagesLoaded = true;
    chat.hasMoreMessages = await _chatRepository.hasMoreMessages(
      peerId,
      stored.length,
    );
    _chatRepository.refreshSummaryFromMessages(chat, stored);
    _fileTransferCoordinator.recoverPendingTransfersForChat(chat);
    developer.log(
      '[chat] ensureChatLoaded peer=$peerId initialLoaded=${stored.length} '
      'hasMore=${chat.hasMoreMessages}',
      name: 'chat',
    );

    _notifyMessageUpdated(peerId);
    _scheduleMissingThumbnailBackfill(chat, stored);
    unawaited(
      _resumeInterruptedIncomingMediaForChat(chat, reason: 'chat-load'),
    );
  }

  Future<void> processLoadedMessages(String peerId, List<Message> stored) {
    return ChatControllerMedia.processLoadedMessages(
      storage: _storage,
      peerId: peerId,
      stored: stored,
      writeStoredMessages: _chatRepository.writeStoredMessages,
      upsertStoredMessages: _chatRepository.upsertStoredMessages,
      deleteStoredMessagesByIds: _chatRepository.deleteStoredMessagesByIds,
      persistChatSummary: (id) async {
        final chat = _chats[id];
        if (chat != null) {
          await _persistChatSummary(chat);
        }
      },
      deleteManagedMediaForMessage: _deleteManagedMediaForMessage,
    );
  }

  Future<bool> loadMoreMessages(String peerId) async {
    final chat = _chats[peerId];
    if (chat == null || !chat.messagesLoaded) {
      developer.log(
        '[chat] loadMore skipped peer=$peerId reason=chat-not-loaded',
        name: 'chat',
      );
      return false;
    }

    if (!chat.hasMoreMessages) {
      developer.log(
        '[chat] loadMore skipped peer=$peerId reason=no-more '
        'loaded=${chat.messages.length}',
        name: 'chat',
      );
      return false;
    }

    final currentCount = chat.messages.length;
    developer.log(
      '[chat] loadMore start peer=$peerId currentCount=$currentCount '
      'pageSize=$paginationLimit',
      name: 'chat',
    );
    final olderMessages = await _chatRepository.readOlderMessages(
      peerId,
      currentCount,
      paginationLimit,
    );

    if (olderMessages.isEmpty) {
      chat.hasMoreMessages = false;
      developer.log(
        '[chat] loadMore empty peer=$peerId currentCount=$currentCount',
        name: 'chat',
      );
      return false;
    }

    await processLoadedMessages(peerId, olderMessages);
    chat.messages.insertAll(0, olderMessages);
    chat.hasMoreMessages = olderMessages.length == paginationLimit;
    developer.log(
      '[chat] loadMore success peer=$peerId fetched=${olderMessages.length} '
      'loadedNow=${chat.messages.length} hasMoreNow=${chat.hasMoreMessages}',
      name: 'chat',
    );

    _notifyMessageUpdated(peerId);
    _scheduleMissingThumbnailBackfill(chat, olderMessages);
    unawaited(
      _resumeInterruptedIncomingMediaForChat(chat, reason: 'load-more'),
    );
    return true;
  }

  Future<void> persistLoadedChat(String peerId) async {
    final chat = _chats[peerId];
    if (chat == null) {
      return;
    }
    await _chatRepository.persistLoadedChat(chat);
  }

  Future<void> unloadChatMessages(String peerId) async {
    final chat = _chats[peerId];
    if (chat == null || !chat.messagesLoaded) {
      developer.log(
        '[chat] unload skipped peer=$peerId reason=not-loaded',
        name: 'chat',
      );
      return;
    }
    final loadedCount = chat.messages.length;
    await _chatRepository.persistLoadedChat(chat);
    chat.messages = <Message>[];
    chat.messagesLoaded = false;
    chat.hasMoreMessages = true;
    developer.log(
      '[chat] unload success peer=$peerId released=$loadedCount '
      'preview=${chat.previewMessage?.id}',
      name: 'chat',
    );
  }

  void schedulePersistLoadedChat(String peerId) {
    unawaited(persistLoadedChat(peerId));
  }

  Future<int?> messageOffsetFromNewest(String peerId, String messageId) {
    return _chatRepository.messageOffsetFromNewest(peerId, messageId);
  }

  Future<String?> firstInitialUnreadMessageId(String peerId) {
    return _chatRepository.firstInitialUnreadMessageId(peerId);
  }

  Future<void> runGroupKeyGc() async {
    final activeGroupIds = _chats.values
        .where((chat) => chat.isGroup || Chat.isGroupLikePeerId(chat.peerId))
        .map((chat) => chat.peerId)
        .toSet();
    activeGroupIds.addAll(_chatSummaryService.knownGroupIds());
    await _groupKeyService.runGc(activeGroupIds: activeGroupIds);
  }

  void _scheduleMissingThumbnailBackfill(Chat chat, List<Message> messages) {
    var candidates = 0;
    var videos = 0;
    var images = 0;
    var missingLocal = 0;
    var alreadyQueued = 0;
    var droppedCount = 0;
    for (final message in messages) {
      if (message.kind == MessageKind.file && _isThumbnailCandidate(message)) {
        candidates += 1;
        if (message.isVideo ||
            (message.mimeType?.trim().toLowerCase().startsWith('video/') ??
                false)) {
          videos += 1;
        } else if (message.isImage ||
            (message.mimeType?.trim().toLowerCase().startsWith('image/') ??
                false)) {
          images += 1;
        }
        final localPath = message.localFilePath?.trim();
        if (localPath == null || localPath.isEmpty) {
          missingLocal += 1;
        }
      }
      if (!_needsThumbnailBackfill(message)) {
        continue;
      }
      final key = '${chat.peerId}|${message.id}';
      if (!_queuedThumbnailBackfills.add(key)) {
        alreadyQueued += 1;
        continue;
      }
      _thumbnailBackfillQueue.add(
        _ThumbnailBackfillItem(peerId: chat.peerId, message: message),
      );
      while (_thumbnailBackfillQueue.length > _maxThumbnailBackfillQueue) {
        final dropped = _thumbnailBackfillQueue.removeFirst();
        droppedCount += 1;
        _queuedThumbnailBackfills.remove(
          '${dropped.peerId}|${dropped.message.id}',
        );
      }
    }
    developer.log(
      '[chat_media] thumbnail backfill schedule peer=${chat.peerId} '
      'batch=${messages.length} candidates=$candidates videos=$videos '
      'images=$images missingLocal=$missingLocal alreadyQueued=$alreadyQueued '
      'dropped=$droppedCount queue=${_thumbnailBackfillQueue.length} '
      'active=$_activeThumbnailBackfills',
      name: 'chat',
      level: 900,
    );
    _pumpThumbnailBackfillQueue();
  }

  bool _needsThumbnailBackfill(Message message) {
    if (message.kind != MessageKind.file || !_isThumbnailCandidate(message)) {
      return false;
    }
    final localPath = message.localFilePath?.trim();
    if (localPath == null || localPath.isEmpty) {
      return false;
    }
    return true;
  }

  bool _isThumbnailCandidate(Message message) {
    final mime = message.mimeType?.trim().toLowerCase();
    if (mime != null &&
        (mime.startsWith('image/') || mime.startsWith('video/'))) {
      return true;
    }
    return message.isImage || message.isVideo;
  }

  void _pumpThumbnailBackfillQueue() {
    while (_activeThumbnailBackfills < _maxConcurrentThumbnailBackfills &&
        _thumbnailBackfillQueue.isNotEmpty) {
      final item = _thumbnailBackfillQueue.removeFirst();
      _activeThumbnailBackfills += 1;
      unawaited(_runThumbnailBackfill(item));
    }
  }

  Future<void> _runThumbnailBackfill(_ThumbnailBackfillItem item) async {
    final key = '${item.peerId}|${item.message.id}';
    final stopwatch = Stopwatch()..start();
    try {
      developer.log(
        '[chat_media] thumbnail backfill start peer=${item.peerId} '
        'messageId=${item.message.id} metadata=redacted '
        'metadata=redacted '
        'local=${item.message.localFilePath ?? ""} '
        'thumb=${item.message.thumbnailPath ?? ""} '
        'queue=${_thumbnailBackfillQueue.length} active=$_activeThumbnailBackfills',
        name: 'chat',
        level: 900,
      );
      final thumbnailPath = await _ensureThumbnail(item.message);
      if (thumbnailPath == null || thumbnailPath.isEmpty) {
        developer.log(
          '[chat_media] thumbnail backfill no-result peer=${item.peerId} '
          'messageId=${item.message.id} '
          'elapsedMs=${stopwatch.elapsedMilliseconds}',
          name: 'chat',
          level: 900,
        );
        return;
      }
      if (thumbnailPath == item.message.thumbnailPath) {
        developer.log(
          '[chat_media] thumbnail backfill same-path peer=${item.peerId} '
          'messageId=${item.message.id} path=$thumbnailPath '
          'elapsedMs=${stopwatch.elapsedMilliseconds}',
          name: 'chat',
          level: 900,
        );
        return;
      }
      await _chatRepository.replaceMessage(
        item.peerId,
        item.message.id,
        (current) =>
            ChatMessageCopy.copy(current, thumbnailPath: thumbnailPath),
      );
      _notifyMessageUpdated(item.peerId);
      developer.log(
        '[chat_media] thumbnail backfill updated peer=${item.peerId} '
        'messageId=${item.message.id} path=$thumbnailPath '
        'elapsedMs=${stopwatch.elapsedMilliseconds}',
        name: 'chat',
        level: 900,
      );
    } catch (error) {
      developer.log(
        '[chat_media] thumbnail backfill failed peer=${item.peerId} '
        'messageId=${item.message.id} error=$error',
        name: 'chat',
      );
    } finally {
      _queuedThumbnailBackfills.remove(key);
      _activeThumbnailBackfills -= 1;
      _pumpThumbnailBackfillQueue();
    }
  }
}

class _ReconciliationInterrupted implements Exception, DiagnosticFailure {
  const _ReconciliationInterrupted();
  @override
  DiagnosticReason get diagnosticReason => DiagnosticReason.cancelled;
}

class _ThumbnailBackfillItem {
  final String peerId;
  final Message message;

  const _ThumbnailBackfillItem({required this.peerId, required this.message});
}
