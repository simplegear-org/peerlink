import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/push/push_event_factory.dart';
import 'package:peerlink/core/runtime/account_membership_update_payload.dart';

void main() {
  const factory = PushEventFactory();

  PushEventDraft directDraft(String? notificationType) {
    return factory.buildDirectMessage(
      senderUserId: 'sender',
      directPeerId: 'recipient',
      messageId: 'message-1',
      notificationType: notificationType,
    );
  }

  group('PushEventFactory', () {
    test('group-key quorum wake preserves the silent direct wire format', () {
      final draft = factory.buildGroupKeyControlWake(
        senderUserId: 'sender',
        recipient: 'recipient',
        messageId: 'operation',
        groupId: 'group',
        version: 3,
        relayHint: const PushRelayHint(
          servers: ['https://relay.test'],
          scopeKind: 'direct',
        ),
      );
      expect(draft.recipientUserIds, ['recipient']);
      expect(draft.notification, isNull);
      expect(draft.delivery.voip, isFalse);
      expect(draft.payload, containsPair('type', 'direct_update'));
      expect(draft.payload, containsPair('purpose', 'control_wakeup'));
      expect(draft.payload, containsPair('wakeUpOnly', true));
      expect(draft.payload, containsPair('groupId', 'group'));
      expect(draft.payload, containsPair('keyVersion', 3));
      expect(draft.payload, containsPair('lastSeq', 'operation'));
      expect(draft.payload, contains('relay'));
    });

    test('group push carries only optional valid key version metadata', () {
      for (final version in <int?>[12, null, 0, -1, 9007199254740992]) {
        final draft = factory.buildGroupMessage(
          senderUserId: 'sender',
          groupId: 'group:1',
          messageId: 'message-1',
          recipientUserIds: const ['recipient'],
          keyVersion: version,
          notificationType: 'text',
        );
        expect(draft.payload['keyVersion'], version == 12 ? 12 : isNull);
        expect(draft.payload.containsKey('groupKey'), isFalse);
        expect(draft.notification?['body'], 'Text');
        expect(draft.delivery.voip, isFalse);
      }
    });

    test('call invite uses both standard and voip delivery', () {
      final draft = factory.buildCallInvite(
        callerUserId: 'caller',
        calleeUserId: 'callee',
        callId: 'call-1',
        mediaType: CallMediaType.audio,
      );

      expect(draft.delivery.standard, isTrue);
      expect(draft.delivery.voip, isTrue);
    });

    test('call end uses distinct terminal push identity', () {
      final invite = factory.buildCallInvite(
        callerUserId: 'caller',
        calleeUserId: 'callee',
        callId: 'call-1',
        mediaType: CallMediaType.audio,
      );
      final end = factory.buildCallEnd(
        callerUserId: 'caller',
        calleeUserId: 'callee',
        callId: 'call-1',
      );

      expect(invite.payload['type'], 'call_invite');
      expect(end.payload['type'], 'call_end');
      expect(end.payload['callAction'], 'end');
      expect(end.payload['mediaType'], 'end');
      expect(end.delivery.standard, isTrue);
      expect(end.delivery.voip, isFalse);
    });

    test('marks message, control and call wake-up purposes explicitly', () {
      final group = factory.buildGroupMessage(
        senderUserId: 'sender',
        groupId: 'group',
        messageId: 'message-1',
        recipientUserIds: const <String>['recipient'],
      );
      final call = factory.buildCallInvite(
        callerUserId: 'caller',
        calleeUserId: 'callee',
        callId: 'call-1',
        mediaType: CallMediaType.audio,
      );
      final control = factory.buildAccountMembershipUpdate(
        senderUserId: 'sender',
        directPeerId: 'recipient',
        update: _membershipUpdate(),
      );

      expect(directDraft('text').payload['purpose'], 'message_wakeup');
      expect(group.payload['purpose'], 'message_wakeup');
      expect(call.payload['purpose'], 'call');
      expect(control.payload['purpose'], 'control_wakeup');
    });

    test('creates visible notifications only for chat content', () {
      for (final type in const <String>[
        'text',
        'photo',
        'video',
        'voice',
        'geo',
        'file',
      ]) {
        expect(directDraft(type).notification, isNotNull, reason: type);
      }
    });

    test('keeps service wake-ups strictly data-only', () {
      for (final type in const <String>[
        'group_key',
        'group_members_update',
        'group_invite',
        'receipt',
        'policy_update',
      ]) {
        expect(directDraft(type).notification, isNull, reason: type);
      }
    });
  });
}

AccountMembershipUpdatePayload _membershipUpdate() =>
    AccountMembershipUpdatePayload.fromJson(<String, dynamic>{
      'type': AccountMembershipUpdatePayload.type,
      'version': AccountMembershipUpdatePayload.version,
      'updateId': 'update-1',
      'accountId': 'account-1',
      'accountIdentity': <String, dynamic>{
        'accountId': 'account-1',
        'devices': const <Map<String, dynamic>>[],
      },
      'actorDeviceId': 'sender',
      'action': 'add',
      'affectedDeviceIds': const <String>['device-1'],
      'updatedAtMs': 1,
      'signature': 'signature',
    });
