// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';

/// Incremental presentation projection for one open chat's message feed.
///
/// Row listenables change independently; the ordered ID list changes only when
/// messages are appended, paginated, removed, or visibility policy changes.
class ChatMessageFeedReadModel {
  ChatMessageFeedReadModel({
    required Chat chat,
    required Stream<String> messageUpdates,
    required bool Function(Message message) isMessageVisible,
  }) : _chat = chat,
       _isMessageVisible = isMessageVisible {
    _rebuildAll();
    _subscription = messageUpdates.listen((peerId) {
      if (peerId == _chat.peerId) synchronize();
    });
  }

  final Chat _chat;
  final bool Function(Message message) _isMessageVisible;
  final ValueNotifier<List<String>> _orderedMessageIds =
      ValueNotifier<List<String>>(const <String>[]);
  final Map<String, ValueNotifier<Message?>> _messages =
      <String, ValueNotifier<Message?>>{};
  final List<String> _sourceMessageIds = <String>[];
  late final StreamSubscription<String> _subscription;

  ValueListenable<List<String>> get orderedMessageIds => _orderedMessageIds;

  ValueListenable<Message?> messageForId(String messageId) =>
      _messages[messageId]!;

  /// Applies the common append/page paths without re-filtering old history.
  void synchronize() {
    final source = _chat.messages;
    final oldCount = _sourceMessageIds.length;
    if (source.length == oldCount) {
      _refreshChangedRows(source);
      return;
    }
    if (source.length > oldCount && _hasKnownSuffix(source, oldCount)) {
      _append(source.skip(oldCount));
      _sourceMessageIds.addAll(source.skip(oldCount).map((item) => item.id));
      return;
    }
    final addedCount = source.length - oldCount;
    if (addedCount > 0 && _hasKnownPrefixAfter(source, addedCount)) {
      _prepend(source.take(addedCount));
      _sourceMessageIds.insertAll(
        0,
        source.take(addedCount).map((item) => item.id),
      );
      return;
    }
    _rebuildAll();
  }

  /// Re-evaluates block/moderation visibility after a policy change.
  void refreshVisibility() => _rebuildAll();

  void dispose() {
    _subscription.cancel();
    _orderedMessageIds.dispose();
    for (final notifier in _messages.values) {
      notifier.dispose();
    }
    _messages.clear();
  }

  bool _hasKnownSuffix(List<Message> source, int oldCount) =>
      oldCount == 0 || source[oldCount - 1].id == _sourceMessageIds.last;

  bool _hasKnownPrefixAfter(List<Message> source, int addedCount) =>
      oldCountIsKnown && source[addedCount].id == _sourceMessageIds.first;

  bool get oldCountIsKnown => _sourceMessageIds.isNotEmpty;

  void _append(Iterable<Message> messages) {
    final next = List<String>.from(_orderedMessageIds.value);
    for (final message in messages) {
      _messages.putIfAbsent(message.id, () => ValueNotifier<Message?>(null));
      if (_isMessageVisible(message)) {
        _messages[message.id]!.value = message;
        next.add(message.id);
      }
    }
    _setOrder(next);
  }

  void _prepend(Iterable<Message> messages) {
    final next = <String>[];
    for (final message in messages) {
      _messages.putIfAbsent(message.id, () => ValueNotifier<Message?>(null));
      if (_isMessageVisible(message)) {
        _messages[message.id]!.value = message;
        next.add(message.id);
      }
    }
    next.addAll(_orderedMessageIds.value);
    _setOrder(next);
  }

  void _refreshChangedRows(List<Message> source) {
    for (final message in source) {
      final notifier = _messages[message.id];
      if (notifier != null && notifier.value != message) {
        notifier.value = _isMessageVisible(message) ? message : null;
      }
    }
  }

  void _rebuildAll() {
    final next = <String>[];
    _sourceMessageIds
      ..clear()
      ..addAll(_chat.messages.map((message) => message.id));
    for (final message in _chat.messages) {
      _messages.putIfAbsent(message.id, () => ValueNotifier<Message?>(null));
      final visible = _isMessageVisible(message);
      _messages[message.id]!.value = visible ? message : null;
      if (visible) next.add(message.id);
    }
    for (final entry in _messages.entries) {
      if (!_sourceMessageIds.contains(entry.key)) entry.value.value = null;
    }
    _setOrder(next);
  }

  void _setOrder(List<String> ids) {
    if (listEquals(_orderedMessageIds.value, ids)) return;
    _orderedMessageIds.value = List<String>.unmodifiable(ids);
  }
}
