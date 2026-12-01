// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'chat_anchored_scroll_controller.dart';

/// An explicit open fixes the list origin to an existing message. Newer rows
/// grow on the negative side of that origin, including in a short/empty chat.
/// Older pagination grows on the positive side without moving the origin.
class ChatAnchoredMessageViewport extends StatefulWidget {
  const ChatAnchoredMessageViewport({
    super.key,
    required this.controller,
    required this.messageIds,
    required this.itemBuilder,
  });
  final ScrollController controller;
  final List<String> messageIds;
  final Widget Function(BuildContext context, String id) itemBuilder;

  @override
  State<ChatAnchoredMessageViewport> createState() => _ViewportState();
}

class _ViewportState extends State<ChatAnchoredMessageViewport> {
  final _centerKey = GlobalKey();
  String? _origin;

  @override
  Widget build(BuildContext context) {
    final ids = widget.messageIds;
    // A removed origin has no surviving anchor; choose the closest remaining
    // message. Ordinary incoming/replay/reorder never resets the origin.
    if (_origin == null || !ids.contains(_origin)) {
      _origin = ids.isEmpty ? null : ids.last;
    }
    final pivot = _origin == null ? -1 : ids.indexOf(_origin!);
    final older = pivot < 0
        ? <String>[]
        : ids.take(pivot + 1).toList().reversed.toList();
    final newer = pivot < 0 ? <String>[] : ids.skip(pivot + 1).toList();
    Widget rows(List<String> messages, {Key? key}) => ChatAnchoredSliverList(
      key: key,
      delegate: SliverChildBuilderDelegate(
        (context, index) => KeyedSubtree(
          key: ValueKey(messages[index]),
          child: widget.itemBuilder(context, messages[index]),
        ),
        childCount: messages.length,
        addRepaintBoundaries: true,
        findChildIndexCallback: (key) {
          if (key is! ValueKey<String>) return null;
          final index = messages.indexOf(key.value);
          return index < 0 ? null : index;
        },
      ),
    );
    return CustomScrollView(
      controller: widget.controller,
      reverse: true,
      center: _centerKey,
      physics: const AlwaysScrollableScrollPhysics(),
      // Keep a bounded neighbourhood available while media rows change height.
      scrollCacheExtent: const ScrollCacheExtent.viewport(2),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 12)),
        rows(newer),
        rows(older, key: _centerKey),
        const SliverToBoxAdapter(child: SizedBox(height: 18)),
      ],
    );
  }
}
