import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/application/chat_list_read_model.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';

void main() {
  test('durable newer preview wins over an older loaded window', () {
    final old = _message('peer', at: DateTime.utc(2026, 1, 1), text: 'old');
    final newMessage = _message(
      'peer',
      at: DateTime.utc(2026, 1, 2),
      text: 'committed in NSE',
    );
    final chat = Chat(
      peerId: 'peer',
      name: 'peer',
      unreadCount: 1,
      messagesLoaded: true,
      previewMessage: old,
    );
    chat.messages.add(old);
    final model = ChatListReadModel(
      chats: () => [chat],
      isChatVisible: (_) => true,
      visiblePreview: (value) => value.lastMessage,
    );
    chat.unreadCount = 2;
    chat.previewMessage = newMessage;
    model.reload();
    expect(model.itemForPeer('peer').value!.unreadCount, 2);
    expect(model.itemForPeer('peer').value!.preview?.text, 'committed in NSE');
    expect(chat.messages.single, same(old));
    expect(chat.messagesLoaded, isTrue);
    model.dispose();
  });

  test('updates only the changed row when its position is unchanged', () {
    final chats = <Chat>[
      _chat('a', at: DateTime(2026, 1, 3)),
      _chat('b', at: DateTime(2026, 1, 2)),
      _chat('c', at: DateTime(2026, 1, 1)),
    ];
    final previewReads = <String, int>{};
    final model = ChatListReadModel(
      chats: () => chats,
      isChatVisible: (_) => true,
      visiblePreview: (chat) {
        previewReads.update(
          chat.peerId,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        return chat.lastMessage;
      },
    );
    var orderUpdates = 0;
    var rowAUpdates = 0;
    var rowBUpdates = 0;
    model.orderedPeerIds.addListener(() => orderUpdates++);
    model.itemForPeer('a').addListener(() => rowAUpdates++);
    model.itemForPeer('b').addListener(() => rowBUpdates++);

    chats[1].unreadCount = 4;
    model.update('b');

    expect(model.orderedPeerIds.value, const ['a', 'b', 'c']);
    expect(orderUpdates, 0);
    expect(rowAUpdates, 0);
    expect(rowBUpdates, 1);
    expect(previewReads, {'a': 1, 'b': 2, 'c': 1});
    expect(model.itemForPeer('b').value!.unreadCount, 4);

    model.dispose();
  });

  test('reorders only when the changed chat timestamp requires it', () {
    final chats = <Chat>[
      _chat('a', at: DateTime(2026, 1, 3)),
      _chat('b', at: DateTime(2026, 1, 2)),
      _chat('c', at: DateTime(2026, 1, 1)),
    ];
    final model = ChatListReadModel(
      chats: () => chats,
      isChatVisible: (_) => true,
      visiblePreview: (chat) => chat.lastMessage,
    );
    var orderUpdates = 0;
    model.orderedPeerIds.addListener(() => orderUpdates++);

    chats[2].messages.add(
      _message('c', at: DateTime(2026, 1, 4), text: 'newest'),
    );
    model.update('c');

    expect(model.orderedPeerIds.value, const ['c', 'a', 'b']);
    expect(orderUpdates, 1);
    expect(model.itemForPeer('c').value!.preview!.text, 'newest');

    model.dispose();
  });
}

Chat _chat(String peerId, {required DateTime at}) => Chat(
  peerId: peerId,
  name: peerId,
  previewMessage: _message(peerId, at: at),
);

Message _message(
  String peerId, {
  required DateTime at,
  String text = 'preview',
}) => Message(
  id: '${peerId}_${at.millisecondsSinceEpoch}',
  peerId: peerId,
  text: text,
  incoming: true,
  timestamp: at,
);
