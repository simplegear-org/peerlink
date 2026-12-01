import 'package:peerlink/core/messaging/reliable_operation_id.dart';
import 'package:test/test.dart';

void main() {
  test('local key-control identity is stable by kind and epoch', () {
    String? id(String kind, int version, String fixture) {
      final prefix = kind == 'groupKey' ? 'key' : 'key_ack';
      return ReliableOperationId.keyControlMessage(
        kind: kind,
        text:
            '__peerlink_group_${prefix}_v1__:{"groupId":"private-group","keyVersion":$version,"fixture":"$fixture"}',
      );
    }

    final ack = id('groupKeyAck', 7, 'first')!;
    expect(id('groupKeyAck', 7, 'second'), ack);
    expect(id('groupKeyAck', 8, 'first'), isNot(ack));
    expect(id('groupKey', 7, 'first'), isNot(ack));
    expect(ack, isNot(contains('private-group')));
  });
  test('pendingMessage uses explicit direct and group prefixes', () {
    expect(
      ReliableOperationId.pendingMessage(
        isGroup: false,
        targetId: 'peer-1',
        messageId: 'm1',
      ),
      'direct:peer-1:m1',
    );
    expect(
      ReliableOperationId.pendingMessage(
        isGroup: true,
        targetId: 'group-1',
        messageId: 'm2',
      ),
      'group:group-1:m2',
    );
  });
}
