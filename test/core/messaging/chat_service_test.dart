import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/network_event_bus.dart';

class _FailingMessaging extends Fake implements ReliableMessagingService {
  Object failure = StateError('queue unavailable');
  @override
  Stream<ReliableSendStatus> get onSendStatus => const Stream.empty();
  @override
  void setIncomingHandler(ReliableIncomingHandler? handler) {}
  @override
  void setInboundReadyProvider(bool Function()? provider) {}
  @override
  Future<ReliableSendReceipt> sendPayload(
    String targetId,
    Map<String, dynamic> payload, {
    MessagingTargetKind targetKind = MessagingTargetKind.direct,
    List<String>? recipients,
    String? messageId,
    bool forcePlain = false,
    bool persistIfNeeded = true,
  }) async => throw failure;
}

void main() {
  test(
    'key controls surface enqueue failure and accept a pending quorum retry',
    () async {
      final reliable = _FailingMessaging();
      final bus = NetworkEventBus();
      final chat = ChatService(reliable, bus);
      addTearDown(bus.dispose);
      addTearDown(chat.dispose);
      for (final kind in ['groupKey', 'groupKeyRequest', 'groupMembers']) {
        await expectLater(
          chat.sendControlMessage('member', kind: kind, text: 'fixture'),
          throwsA(same(reliable.failure)),
        );
      }
      reliable.failure = RelayWriteException(RelayWriteReceipt.empty);
      await chat.sendControlMessage(
        'member',
        kind: 'groupKey',
        text: 'fixture',
      );
      reliable.failure = RelayGroupMembershipRejected.sender(
        RelayWriteReceipt.empty,
      );
      await expectLater(
        chat.sendPayload(
          'group:fixture',
          targetKind: ChatPayloadTargetKind.group,
          recipients: ['member'],
          text: 'fixture',
        ),
        throwsA(same(reliable.failure)),
      );
    },
  );
  test('resolveIncomingChatTargetPeerId uses groupId for group envelopes', () {
    final targetPeerId = resolveIncomingChatTargetPeerId(
      sourcePeerId: 'sender-peer',
      groupId: 'group:123',
    );

    expect(targetPeerId, 'group:123');
  });

  test('resolveIncomingChatTargetPeerId falls back to source peer', () {
    final targetPeerId = resolveIncomingChatTargetPeerId(
      sourcePeerId: 'sender-peer',
      groupId: '   ',
    );

    expect(targetPeerId, 'sender-peer');
  });

  test('ChatMessage preserves senderPeerId separately from target peer', () {
    final message = ChatMessage(
      id: 'm1',
      peerId: 'group:123',
      senderPeerId: 'sender-peer',
      sentAtMs: 1720000000000,
      text: 'hello',
    );

    expect(message.peerId, 'group:123');
    expect(message.senderPeerId, 'sender-peer');
    expect(ChatMessage.fromJson(message.toJson()).senderPeerId, 'sender-peer');
    expect(ChatMessage.fromJson(message.toJson()).sentAtMs, 1720000000000);
  });
}
