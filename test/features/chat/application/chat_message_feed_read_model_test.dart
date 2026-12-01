import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/application/chat_message_feed_read_model.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';

void main() {
  test('appending one message does not re-project existing history', () async {
    final chat = Chat(peerId: 'peer', name: 'Peer');
    chat.messages.addAll(
      List<Message>.generate(1000, (index) => _message(index)),
    );
    final updates = StreamController<String>.broadcast();
    var visibilityChecks = 0;
    final model = ChatMessageFeedReadModel(
      chat: chat,
      messageUpdates: updates.stream,
      isMessageVisible: (message) {
        visibilityChecks++;
        return true;
      },
    );
    final initialChecks = visibilityChecks;
    var firstRowUpdates = 0;
    model.messageForId('0').addListener(() => firstRowUpdates++);

    chat.messages.add(_message(1000));
    updates.add(chat.peerId);
    await Future<void>.delayed(Duration.zero);

    expect(model.orderedMessageIds.value.length, 1001);
    expect(visibilityChecks - initialChecks, 1);
    expect(firstRowUpdates, 0);

    await updates.close();
    model.dispose();
  });

  test('receipt replacement invalidates only its message row', () async {
    final chat = Chat(peerId: 'peer', name: 'Peer');
    chat.messages.addAll(List<Message>.generate(3, _message));
    final updates = StreamController<String>.broadcast();
    final model = ChatMessageFeedReadModel(
      chat: chat,
      messageUpdates: updates.stream,
      isMessageVisible: (_) => true,
    );
    var firstRowUpdates = 0;
    var secondRowUpdates = 0;
    model.messageForId('0').addListener(() => firstRowUpdates++);
    model.messageForId('1').addListener(() => secondRowUpdates++);

    chat.messages[1] = Message(
      id: '1',
      peerId: 'peer',
      text: '1',
      incoming: false,
      timestamp: DateTime(2026, 1, 1, 0, 0, 1),
      receiptStatus: MessageReceiptStatus.delivered,
    );
    updates.add(chat.peerId);
    await Future<void>.delayed(Duration.zero);

    expect(firstRowUpdates, 0);
    expect(secondRowUpdates, 1);
    expect(
      model.messageForId('1').value!.receiptStatus,
      MessageReceiptStatus.delivered,
    );

    await updates.close();
    model.dispose();
  });
}

Message _message(int index) => Message(
  id: '$index',
  peerId: 'peer',
  text: '$index',
  incoming: index.isEven,
  timestamp: DateTime(2026, 1, 1).add(Duration(seconds: index)),
);
