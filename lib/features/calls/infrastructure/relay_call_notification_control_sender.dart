// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';

/// Uses the existing signed call-control wire format. The platform action queue
/// owns retries, so this sender never writes the foreground messaging outbox.
class RelayCallNotificationControlSender {
  RelayCallNotificationControlSender({
    required ReliableMessagingService messaging,
    bool ownsMessaging = true,
  }) : _messaging = messaging,
       _ownsMessaging = ownsMessaging;
  final ReliableMessagingService _messaging;
  final bool _ownsMessaging;

  static String operationId({required String peerId, required String callId}) {
    final normalizedPeerId = peerId.trim();
    final normalizedCallId = callId.trim();
    if (normalizedPeerId.isEmpty || normalizedCallId.isEmpty) {
      throw ArgumentError('peerId and callId are required');
    }
    return 'call_reject:${Uri.encodeComponent(normalizedPeerId)}:'
        '${Uri.encodeComponent(normalizedCallId)}';
  }

  Future<void> send({
    required String peerId,
    required String callId,
    required String text,
  }) async {
    final messageId = operationId(peerId: peerId, callId: callId);
    final message = ChatMessage(
      id: messageId,
      peerId: peerId,
      text: text,
      kind: 'callControl',
    );
    final result = await _messaging.sendPayload(
      peerId,
      message.toJson(),
      messageId: message.id,
      forcePlain: true,
      persistIfNeeded: false,
    );
    if (!result.sent) {
      throw StateError('Call decline relay delivery unavailable');
    }
  }

  Future<void> dispose() =>
      _ownsMessaging ? _messaging.dispose() : Future<void>.value();
}
