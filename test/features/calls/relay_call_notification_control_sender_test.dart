import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/calls/infrastructure/relay_call_notification_control_sender.dart';

void main() {
  test('call reject operation ID is deterministic per peer and call', () {
    final first = RelayCallNotificationControlSender.operationId(
      peerId: 'peer-a',
      callId: 'call-1',
    );
    final retry = RelayCallNotificationControlSender.operationId(
      peerId: 'peer-a',
      callId: 'call-1',
    );
    final otherCall = RelayCallNotificationControlSender.operationId(
      peerId: 'peer-a',
      callId: 'call-2',
    );
    final otherPeer = RelayCallNotificationControlSender.operationId(
      peerId: 'peer-b',
      callId: 'call-1',
    );

    expect(first, 'call_reject:peer-a:call-1');
    expect(retry, first);
    expect(otherCall, isNot(first));
    expect(otherPeer, isNot(first));

    expect(
      RelayCallNotificationControlSender.operationId(
        peerId: 'peer:a',
        callId: 'b:c',
      ),
      'call_reject:peer%3Aa:b%3Ac',
    );
  });

  test('call reject operation ID rejects empty identity parts', () {
    expect(
      () => RelayCallNotificationControlSender.operationId(
        peerId: '',
        callId: 'call',
      ),
      throwsArgumentError,
    );
    expect(
      () => RelayCallNotificationControlSender.operationId(
        peerId: 'peer',
        callId: ' ',
      ),
      throwsArgumentError,
    );
  });
}
