// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/foundation.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';

/// Presentation-ready, incrementally maintained projection for the Chats list.
///
/// The model owns ordering and peer-scoped row invalidation. It deliberately
/// computes a preview when chat state changes, never from a tile build.
class ChatListReadModel {
  ChatListReadModel({
    required Iterable<Chat> Function() chats,
    required bool Function(Chat chat) isChatVisible,
    required Message? Function(Chat chat) visiblePreview,
  }) : _chats = chats,
       _isChatVisible = isChatVisible,
       _visiblePreview = visiblePreview {
    reload();
  }

  final Iterable<Chat> Function() _chats;
  final bool Function(Chat chat) _isChatVisible;
  final Message? Function(Chat chat) _visiblePreview;
  final ValueNotifier<List<String>> _orderedPeerIds =
      ValueNotifier<List<String>>(const <String>[]);
  final Map<String, ValueNotifier<ChatListItem?>> _items =
      <String, ValueNotifier<ChatListItem?>>{};

  ValueListenable<List<String>> get orderedPeerIds => _orderedPeerIds;

  ValueListenable<ChatListItem?> itemForPeer(String peerId) => _items[peerId]!;

  /// Reconciles all chats after a structural change such as initial loading.
  void reload() {
    final visible = _chats().where(_isChatVisible).toList(growable: false)
      ..sort(_compareChats);
    final visibleIds = visible
        .map((chat) => chat.peerId)
        .toList(growable: false);
    final visibleIdSet = visibleIds.toSet();

    for (final chat in visible) {
      _setItem(chat);
    }
    for (final entry in _items.entries) {
      if (!visibleIdSet.contains(entry.key)) {
        entry.value.value = null;
      }
    }
    _setOrder(visibleIds);
  }

  /// Applies a single chat mutation without re-sorting the whole list.
  void update(String peerId) {
    final normalizedPeerId = peerId.trim();
    if (normalizedPeerId.isEmpty) {
      reload();
      return;
    }

    Chat? chat;
    for (final candidate in _chats()) {
      if (candidate.peerId == normalizedPeerId) {
        chat = candidate;
        break;
      }
    }
    if (chat == null || !_isChatVisible(chat)) {
      _items[normalizedPeerId]?.value = null;
      _removeFromOrder(normalizedPeerId);
      return;
    }

    _setItem(chat);
    final next = List<String>.from(_orderedPeerIds.value)
      ..remove(normalizedPeerId);
    final insertAt = _insertionIndex(next, chat);
    next.insert(insertAt, normalizedPeerId);
    _setOrder(next);
  }

  void dispose() {
    _orderedPeerIds.dispose();
    for (final item in _items.values) {
      item.dispose();
    }
    _items.clear();
  }

  void _setItem(Chat chat) {
    final item = ChatListItem(
      chat: chat,
      name: chat.name,
      preview: _visiblePreview(chat),
      unreadCount: chat.unreadCount,
      lastMessageAt: chat.lastMessage?.timestamp,
    );
    (_items[chat.peerId] ??= ValueNotifier<ChatListItem?>(null)).value = item;
  }

  int _insertionIndex(List<String> peerIds, Chat chat) {
    for (var index = 0; index < peerIds.length; index++) {
      final other = _items[peerIds[index]]?.value;
      if (other == null || _compareItems(chat, other) < 0) {
        return index;
      }
    }
    return peerIds.length;
  }

  void _removeFromOrder(String peerId) {
    final next = List<String>.from(_orderedPeerIds.value)..remove(peerId);
    _setOrder(next);
  }

  void _setOrder(List<String> peerIds) {
    final current = _orderedPeerIds.value;
    if (listEquals(current, peerIds)) {
      return;
    }
    _orderedPeerIds.value = List<String>.unmodifiable(peerIds);
  }

  int _compareChats(Chat left, Chat right) => _compareTimestamp(
    left.lastMessage?.timestamp,
    right.lastMessage?.timestamp,
  );

  int _compareItems(Chat chat, ChatListItem item) =>
      _compareTimestamp(chat.lastMessage?.timestamp, item.lastMessageAt);

  int _compareTimestamp(DateTime? left, DateTime? right) {
    final leftValue = left ?? DateTime(0);
    final rightValue = right ?? DateTime(0);
    return rightValue.compareTo(leftValue);
  }
}

class ChatListItem {
  const ChatListItem({
    required this.chat,
    required this.name,
    required this.preview,
    required this.unreadCount,
    required this.lastMessageAt,
  });

  final Chat chat;
  final String name;
  final Message? preview;
  final int unreadCount;
  final DateTime? lastMessageAt;
}
