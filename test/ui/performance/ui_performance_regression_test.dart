import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/node/peer_presence.dart';
import 'package:peerlink/features/chat/application/chat_list_read_model.dart';
import 'package:peerlink/features/chat/application/chat_message_feed_read_model.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/ui/state/presence_service.dart';
import 'package:peerlink/ui/widgets/unread_messages_navigation_destination.dart';

void main() {
  test(
    '100 chats: one update notifies only its row without structural update',
    () {
      final chats = List<Chat>.generate(
        100,
        (index) =>
            _chat(index, at: DateTime(2026, 1, 1).add(Duration(days: index))),
      );
      final model = ChatListReadModel(
        chats: () => chats,
        isChatVisible: (_) => true,
        visiblePreview: (chat) => chat.lastMessage,
      );
      var structuralUpdates = 0;
      final rowUpdates = <String, int>{};
      model.orderedPeerIds.addListener(() => structuralUpdates++);
      for (final chat in chats) {
        model
            .itemForPeer(chat.peerId)
            .addListener(
              () => rowUpdates.update(
                chat.peerId,
                (count) => count + 1,
                ifAbsent: () => 1,
              ),
            );
      }

      const changedPeerId = 'peer-050';
      chats[50].unreadCount = 1;
      model.update(changedPeerId);

      expect(structuralUpdates, 0);
      expect(rowUpdates, {changedPeerId: 1});
      model.dispose();
    },
  );

  test(
    '100 contacts: presence update notifies only its peer snapshot',
    () async {
      final presence = _FakePresenceApi();
      final service = PresenceService(presence: presence);
      final updates = <String, int>{};
      for (var index = 0; index < 100; index++) {
        final peerId = 'peer-${index.toString().padLeft(3, '0')}';
        service
            .snapshotForPeer(peerId)
            .addListener(
              () => updates.update(
                peerId,
                (count) => count + 1,
                ifAbsent: () => 1,
              ),
            );
      }

      const changedPeerId = 'peer-042';
      presence.events.add(
        PeerPresenceUpdate(
          peerId: changedPeerId,
          isOnline: true,
          observedAt: DateTime(2026, 9, 30),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(updates, {changedPeerId: 1});
      await service.dispose();
      await presence.dispose();
    },
  );

  test(
    '1000 messages: receipt replacement notifies only its message row',
    () async {
      final chat = Chat(peerId: 'peer', name: 'Peer')
        ..messages.addAll(List<Message>.generate(1000, _message));
      final messageUpdates = StreamController<String>.broadcast();
      final model = ChatMessageFeedReadModel(
        chat: chat,
        messageUpdates: messageUpdates.stream,
        isMessageVisible: (_) => true,
      );
      var structuralUpdates = 0;
      final rowUpdates = <String, int>{};
      model.orderedMessageIds.addListener(() => structuralUpdates++);
      for (final message in chat.messages) {
        model
            .messageForId(message.id)
            .addListener(
              () => rowUpdates.update(
                message.id,
                (count) => count + 1,
                ifAbsent: () => 1,
              ),
            );
      }

      const changedMessageId = '500';
      chat.messages[500] = Message(
        id: changedMessageId,
        peerId: chat.peerId,
        text: changedMessageId,
        incoming: false,
        timestamp: DateTime(2026, 1, 1).add(const Duration(seconds: 500)),
        receiptStatus: MessageReceiptStatus.delivered,
      );
      messageUpdates.add(chat.peerId);
      await Future<void>.delayed(Duration.zero);

      expect(structuralUpdates, 0);
      expect(rowUpdates, {changedMessageId: 1});
      await messageUpdates.close();
      model.dispose();
    },
  );

  test('1000-message feed is unchanged by a peer presence update', () async {
    final chat = Chat(peerId: 'peer', name: 'Peer')
      ..messages.addAll(List<Message>.generate(1000, _message));
    final messageUpdates = StreamController<String>.broadcast();
    final model = ChatMessageFeedReadModel(
      chat: chat,
      messageUpdates: messageUpdates.stream,
      isMessageVisible: (_) => true,
    );
    var feedUpdates = 0;
    model.orderedMessageIds.addListener(() => feedUpdates++);
    final presence = _FakePresenceApi();
    final service = PresenceService(presence: presence);
    service.snapshotForPeer(chat.peerId);

    presence.events.add(
      PeerPresenceUpdate(
        peerId: chat.peerId,
        isOnline: true,
        observedAt: DateTime(2026, 9, 30),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(feedUpdates, 0);
    await service.dispose();
    await presence.dispose();
    await messageUpdates.close();
    model.dispose();
  });

  testWidgets('50 unread updates do not rebuild the presentation shell', (
    tester,
  ) async {
    final unread = ValueNotifier<int>(0);
    var shellBuilds = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            shellBuilds++;
            return Scaffold(
              bottomNavigationBar: NavigationBar(
                destinations: [
                  UnreadMessagesNavigationDestination(
                    unreadMessagesCount: unread,
                    label: 'Chats',
                  ),
                  const NavigationDestination(
                    icon: Icon(Icons.settings),
                    label: 'Settings',
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );

    for (var count = 1; count <= 50; count++) {
      unread.value = count;
    }
    await tester.pump();

    expect(shellBuilds, 1);
    expect(find.text('50'), findsOneWidget);
    unread.dispose();
  });

  test('Chat close keeps global cache and idle Settings does not poll', () {
    final chatScreen = File(
      'lib/ui/screens/chat_screen.dart',
    ).readAsStringSync();
    final settingsScreen = File(
      'lib/ui/screens/settings_screen.dart',
    ).readAsStringSync();

    expect(chatScreen, isNot(contains('imageCache.clear()')));
    expect(chatScreen, isNot(contains('imageCache.clearLiveImages()')));
    expect(
      RegExp(
        r'if \(controller\.outgoingAccountPairingRequest == null &&\s*'
        r'!controller\.hasActiveAccountPairingSession\) \{\s*'
        r'_pairingRefreshTimer\?\.cancel\(\);\s*'
        r'_pairingRefreshTimer = null;\s*return;',
        dotAll: true,
      ).hasMatch(settingsScreen),
      isTrue,
      reason: 'Idle Settings must not leave its pairing timer active.',
    );
  });

  test('UI performance architecture guards reject known hot-path regressions', () {
    final chatScreen = File(
      'lib/ui/screens/chat_screen.dart',
    ).readAsStringSync();
    final contactsScreen = File(
      'lib/ui/screens/contacts_screen.dart',
    ).readAsStringSync();
    final settingsScreen = File(
      'lib/ui/screens/settings_screen.dart',
    ).readAsStringSync();

    expect(
      RegExp(
        r'messageUpdatesStream[\s\S]{0,500}\.listen\([\s\S]{0,500}setState\(',
      ).hasMatch(chatScreen),
      isFalse,
      reason:
          'Message events must update scoped read models, not Chat root state.',
    );
    final buildStart = chatScreen.indexOf('Widget build(BuildContext context)');
    final buildEnd = chatScreen.indexOf('void _dismissKeyboardIfInputEmpty');
    expect(
      chatScreen.substring(buildStart, buildEnd),
      isNot(contains('visibleMessages(')),
      reason: 'ChatScreen.build must consume the cached message projection.',
    );
    expect(chatScreen, isNot(contains('imageCache.clear()')));
    expect(chatScreen, isNot(contains('imageCache.clearLiveImages()')));
    expect(contactsScreen, isNot(contains('Timer.periodic')));
    expect(
      RegExp(
        r'Timer\.periodic\(const Duration\(seconds: 2\),[\s\S]{0,300}'
        r'if \(controller\.outgoingAccountPairingRequest == null',
      ).hasMatch(settingsScreen),
      isFalse,
      reason:
          'Settings must decide whether polling is needed before scheduling it.',
    );
  });

  test('animated UI surfaces keep scoped repaint boundaries', () {
    final messageList = File(
      'lib/ui/screens/chat_screen_message_list.dart',
    ).readAsStringSync();
    final chatScreen = File(
      'lib/ui/screens/chat_screen.dart',
    ).readAsStringSync();
    final swipeTile = File(
      'lib/ui/widgets/swipe_delete_tile.dart',
    ).readAsStringSync();

    expect(messageList, contains('ChatAnchoredMessageViewport'));
    final viewport = File(
      'lib/ui/screens/chat_anchored_message_viewport.dart',
    ).readAsStringSync();
    expect(viewport, contains('addRepaintBoundaries: true'));
    expect(
      RegExp(
        r'valueListenable: _composerRevision,[\s\S]*?'
        r'RepaintBoundary\(child: _buildComposer\(\)',
      ).hasMatch(chatScreen),
      isTrue,
    );
    expect(swipeTile, contains('RepaintBoundary(child: widget.foreground)'));
  });

  test('list media uses bounded, reusable image decode keys', () {
    final avatar = File('lib/ui/widgets/peer_avatar.dart').readAsStringSync();
    final filePreview = File(
      'lib/ui/widgets/message_bubble_file_preview.dart',
    ).readAsStringSync();
    final thumbnailService = File(
      'lib/features/chat/application/chat_media_thumbnail_service.dart',
    ).readAsStringSync();
    final videoPreview = File(
      'lib/ui/widgets/message_bubble_video_preview.dart',
    ).readAsStringSync();

    expect(avatar, contains('cacheWidth: cacheExtent'));
    expect(
      avatar,
      contains(
        'cacheHeight: widget.imageFit == BoxFit.contain ? null : cacheExtent',
      ),
    );
    expect(filePreview, contains('cacheWidth: imageCacheWidth'));
    expect(filePreview, contains('cacheHeight: imageCacheHeight'));
    expect(thumbnailService, contains('await Isolate.run('));
    // Video preview now decodes a bounded local thumbnail, never the video.
    expect(videoPreview, contains('cacheWidth: 640'));
    expect(videoPreview, contains('cacheHeight: 440'));
  });

  test('long lists preserve keyed rows through structural changes', () {
    final chats = File('lib/ui/screens/chats_screen.dart').readAsStringSync();
    final contacts = File(
      'lib/ui/screens/contacts_screen.dart',
    ).readAsStringSync();
    final messages = File(
      'lib/ui/screens/chat_screen_message_list.dart',
    ).readAsStringSync();
    final chatScreen = File(
      'lib/ui/screens/chat_screen.dart',
    ).readAsStringSync();

    expect(chats, contains('SliverChildBuilderDelegate'));
    expect(chats, contains("ValueKey<String>('chat-\$peerId')"));
    expect(chats, contains('findChildIndexCallback'));
    expect(chats, isNot(contains('shrinkWrap: true')));
    expect(
      contacts,
      contains("ValueKey<String>('contact-\${contact.peerId}')"),
    );
    expect(contacts, contains('findChildIndexCallback'));
    final viewport = File(
      'lib/ui/screens/chat_anchored_message_viewport.dart',
    ).readAsStringSync();
    expect(viewport, contains('SliverChildBuilderDelegate'));
    expect(messages, contains("ValueKey<String>('message-\$messageId')"));
    expect(viewport, contains('findChildIndexCallback'));
    expect(chatScreen, isNot(contains('shrinkWrap: true')));
  });

  test('UI hot paths do not stat media files synchronously', () {
    final mediaViewer = File(
      'lib/ui/screens/media_viewer_view.dart',
    ).readAsStringSync();
    final fileAvailability = File(
      'lib/ui/widgets/message_file_availability_cache.dart',
    ).readAsStringSync();

    expect(mediaViewer, isNot(contains('existsSync()')));
    expect(mediaViewer, contains('MessageFileAvailabilityCache.exists'));
    expect(fileAvailability, contains('static const int _maxConcurrentChecks'));
    expect(
      fileAvailability,
      contains('static final Map<String, Future<bool>>'),
    );
  });

  test('persistent tabs retain state without hidden UI work', () {
    final app = File('lib/ui/ui_app.dart').readAsStringSync();
    final contacts = File(
      'lib/ui/screens/contacts_screen.dart',
    ).readAsStringSync();
    final chats = File('lib/ui/screens/chats_screen.dart').readAsStringSync();
    final calls = File('lib/ui/screens/calls_screen.dart').readAsStringSync();
    final settings = File(
      'lib/ui/screens/settings_screen.dart',
    ).readAsStringSync();
    final chatScreen = File(
      'lib/ui/screens/chat_screen.dart',
    ).readAsStringSync();

    expect(app, contains('body: IndexedStack('));
    expect(app, contains('HeroMode(enabled: i == index, child: screens[i])'));
    expect(app, contains('isVisible: index == 0'));
    expect(app, contains('isVisible: index == 3'));
    expect(contacts, contains('if (!mounted || !widget.isVisible)'));
    expect(chats, contains('_VisibilityAwareValueListenableBuilder'));
    expect(calls, contains('if (!mounted || !widget.isVisible)'));
    expect(settings, contains('if (!widget.isVisible)'));
    expect(settings, contains('_pairingRefreshTimer?.cancel()'));
    expect(chatScreen, contains('unloadChatMessages(widget.chat.peerId)'));
  });
}

Chat _chat(int index, {required DateTime at}) => Chat(
  peerId: 'peer-${index.toString().padLeft(3, '0')}',
  name: 'Peer $index',
  previewMessage: Message(
    id: 'preview-$index',
    peerId: 'peer-${index.toString().padLeft(3, '0')}',
    text: 'preview',
    incoming: true,
    timestamp: at,
  ),
);

Message _message(int index) => Message(
  id: '$index',
  peerId: 'peer',
  text: '$index',
  incoming: index.isEven,
  timestamp: DateTime(2026, 1, 1).add(Duration(seconds: index)),
);

class _FakePresenceApi implements PresenceApi {
  final StreamController<PeerPresenceUpdate> events =
      StreamController<PeerPresenceUpdate>.broadcast();

  @override
  Stream<PeerPresenceUpdate> get peerPresenceStream => events.stream;

  Future<void> dispose() => events.close();
}
