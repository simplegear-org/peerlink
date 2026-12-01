import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/ui/state/chat_controller.dart';
import 'package:peerlink/ui/screens/chat_screen_scroll_coordinator.dart';
import 'package:peerlink/ui/screens/chat_anchored_message_viewport.dart';

class _Controller extends Fake implements ChatController {
  _Controller(this.chat);
  final Chat chat;
  int reads = 0;
  @override
  Future<String?> firstInitialUnreadMessageId(String peerId) async => null;
  @override
  Future<void> markChatAsRead(String peerId) async {
    reads++;
    chat.unreadCount = 0;
    for (final message in chat.messages) {
      message.isRead = true;
    }
  }
}

void main() {
  testWidgets(
    'initial viewport waits for loaded history before resolving unread divider',
    (tester) async {
      final chat = Chat(
        peerId: 'peer',
        name: 'Peer',
        messagesLoaded: false,
        hasMoreMessages: false,
      );
      final controller = _Controller(chat);
      final keys = <String, GlobalKey>{};
      late BuildContext context;
      late StateSetter rebuild;
      var mounted = true;
      late ChatScreenScrollCoordinator coordinator;
      coordinator = ChatScreenScrollCoordinator(
        readClock: tester.binding.clock.now,
        unreadDividerKey: GlobalKey(),
        chat: () => chat,
        controller: () => controller,
        context: () => context,
        isMounted: () => mounted,
        refresh: () {
          if (mounted) rebuild(() {});
        },
        messageKeyFor: (id) => keys.putIfAbsent(id, GlobalKey.new),
        isInitialUnreadAnchor: (message) => message.incoming && !message.isRead,
        showPlaceholder: (_) {},
      );

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (ctx, setState) {
              context = ctx;
              rebuild = setState;
              return ChatAnchoredMessageViewport(
                controller: coordinator.scrollController,
                messageIds: chat.messages.map((m) => m.id).toList(),
                itemBuilder: (_, id) => Column(
                  children: [
                    if (coordinator.unreadDividerMessageId == id)
                      SizedBox(
                        key: coordinator.unreadDividerKey,
                        height: 28,
                        child: const Text('Unread'),
                      ),
                    SizedBox(
                      key: keys.putIfAbsent(id, GlobalKey.new),
                      height: 70,
                      child: Text(id),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      coordinator.scheduleInitialViewport();
      await tester.pump();
      expect(coordinator.initialPositionApplied, isFalse);
      expect(coordinator.unreadDividerMessageId, isNull);

      rebuild(() {
        chat.messagesLoaded = true;
        chat.messages.addAll([
          Message(
            id: 'read',
            peerId: 'peer',
            text: 'read',
            incoming: true,
            isRead: true,
            timestamp: DateTime(2026),
          ),
          Message(
            id: 'first-unread',
            peerId: 'peer',
            text: 'unread',
            incoming: true,
            isRead: false,
            timestamp: DateTime(2026, 1, 1, 0, 1),
          ),
        ]);
        chat.unreadCount = 1;
      });
      await tester.pump();
      coordinator.scheduleInitialViewport();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (coordinator.initialPositionApplied) break;
      }
      expect(coordinator.unreadDividerMessageId, 'first-unread');
      expect(coordinator.initialPositionApplied, isTrue);
      mounted = false;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
      coordinator.dispose();
    },
  );

  testWidgets(
    'visible arrival clears badge without moving the viewport; cached arrival does not',
    (tester) async {
      final chat =
          Chat(
              peerId: 'peer',
              name: 'Peer',
              messagesLoaded: true,
              hasMoreMessages: false,
            )
            ..messages = List.generate(
              0,
              (i) => Message(
                id: '$i',
                peerId: 'peer',
                text: '$i',
                incoming: true,
                timestamp: DateTime(2026),
                isRead: true,
              ),
            );
      final controller = _Controller(chat);
      final keys = <String, GlobalKey>{};
      late BuildContext context;
      late StateSetter update;
      var mounted = true;
      final coordinator = ChatScreenScrollCoordinator(
        readClock: tester.binding.clock.now,
        unreadDividerKey: GlobalKey(),
        chat: () => chat,
        controller: () => controller,
        context: () => context,
        isMounted: () => mounted,
        refresh: () {},
        messageKeyFor: (id) => keys.putIfAbsent(id, GlobalKey.new),
        isInitialUnreadAnchor: (_) => false,
        showPlaceholder: (_) {},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (ctx, setState) {
              context = ctx;
              update = setState;
              return NotificationListener<ScrollNotification>(
                onNotification: coordinator.handleMessageListScrollNotification,
                child: ChatAnchoredMessageViewport(
                  controller: coordinator.scrollController,
                  messageIds: chat.messages.map((m) => m.id).toList(),
                  itemBuilder: (_, id) => SizedBox(
                    key: keys.putIfAbsent(id, GlobalKey.new),
                    height: 60,
                    child: Text(id),
                  ),
                ),
              );
            },
          ),
        ),
      );
      coordinator.scheduleInitialViewport();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(coordinator.initialPositionApplied, isTrue);
      final before = coordinator.scrollController.offset;
      update(() {
        chat.messages.add(
          Message(
            id: 'arrival',
            peerId: 'peer',
            text: 'new',
            incoming: true,
            timestamp: DateTime(2026),
          ),
        );
        chat.unreadCount = 1;
      });
      coordinator.scheduleVisibleReadCheck();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(chat.unreadCount, 0);
      expect(coordinator.scrollController.offset, before);
      final reads = controller.reads;

      update(() {
        chat.messages.insertAll(
          0,
          List.generate(
            30,
            (i) => Message(
              id: 'old-$i',
              peerId: 'peer',
              text: 'old',
              incoming: true,
              timestamp: DateTime(2026),
              isRead: true,
            ),
          ),
        );
      });
      await tester.pump();
      coordinator.scrollController.jumpTo(400);
      await tester.pump();
      update(() {
        chat.messages.add(
          Message(
            id: 'offscreen',
            peerId: 'peer',
            text: 'new',
            incoming: true,
            timestamp: DateTime(2026),
          ),
        );
        chat.unreadCount = 1;
      });
      coordinator.scheduleVisibleReadCheck();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(chat.unreadCount, 1);
      expect(controller.reads, reads);

      // Desktop wheel/trackpad and ballistic scrolling have no dragDetails.
      coordinator.scrollController.jumpTo(
        coordinator.scrollController.position.minScrollExtent,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(chat.unreadCount, 0);
      expect(controller.reads, reads + 1);

      // A route covering the chat must not acknowledge new messages.
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('covered')),
        ),
      );
      await tester.pumpAndSettle();
      chat.unreadCount = 1;
      coordinator.scheduleVisibleReadCheck();
      await tester.pump();
      expect(chat.unreadCount, 1);
      expect(controller.reads, reads + 1);
      mounted = false;
      await tester.pumpWidget(const SizedBox());
      coordinator.dispose();
    },
  );
}
