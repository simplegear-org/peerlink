import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/domain/chat.dart';

void main() {
  test(
    'participant management requires both membership and a permitted role',
    () {
      final chat = Chat(
        peerId: 'group:roles',
        name: 'Roles',
        isGroup: true,
        ownerPeerId: 'owner',
        memberPeerIds: ['owner', 'admin', 'second', 'participant'],
        adminPeerIds: ['admin', 'second', 'removed'],
      );
      for (final actor in ['owner', 'admin']) {
        expect(chat.canManageParticipants(actor), isTrue);
        expect(chat.canRemoveParticipant(actor, 'participant'), isTrue);
        expect(chat.canRemoveParticipant(actor, 'owner'), isFalse);
        expect(chat.canRemoveParticipant(actor, actor), isFalse);
      }
      expect(chat.canRemoveParticipant('admin', 'second'), isFalse);
      expect(chat.canRemoveParticipant('owner', 'second'), isTrue);
      for (final actor in ['removed', 'participant', 'stranger']) {
        expect(chat.canManageParticipants(actor), isFalse);
        expect(chat.canRemoveParticipant(actor, 'participant'), isFalse);
      }
    },
  );
  test('preserves additive group administrator peer ids', () {
    final chat = Chat(
      peerId: 'group:roles',
      name: 'Roles',
      isGroup: true,
      memberPeerIds: <String>['owner', 'admin'],
      adminPeerIds: <String>['admin'],
      delegationVersion: 4,
      adminDelegations: <String, Map<String, dynamic>>{
        'admin': <String, dynamic>{'ownerSig': 'signature'},
      },
      ownerPeerId: 'owner',
    );

    final restored = Chat.fromJson(chat.toJson());

    expect(restored.ownerPeerId, 'owner');
    expect(restored.adminPeerIds, <String>['admin']);
    expect(restored.delegationVersion, 4);
    expect(restored.adminDelegations['admin']?['ownerSig'], 'signature');
  });
}
