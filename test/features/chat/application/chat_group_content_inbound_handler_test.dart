import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/chat/application/chat_group_content_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_group_control_inbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';

const _groupId = 'group:1';
const _owner = 'owner-peer';
const _local = 'local-peer';

Future<Map<String, dynamic>> _validDelegation({
  required String groupId,
  required String adminPeerId,
  required int delegationVersion,
}) async {
  final algorithm = Ed25519();
  final keyPair = await algorithm.newKeyPair();
  final publicKey = await keyPair.extractPublicKey();
  final expiresAtMs = DateTime.now()
      .add(const Duration(minutes: 1))
      .millisecondsSinceEpoch;
  const permissions = <String>['members:add', 'members:remove'];
  const protectedPeerIds = <String>[];
  final payload = utf8.encode(
    'v1|$groupId|$adminPeerId|${permissions.join(',')}|$expiresAtMs|'
    '$delegationVersion|${protectedPeerIds.join(',')}',
  );
  final signature = await algorithm.sign(payload, keyPair: keyPair);
  return <String, dynamic>{
    'version': 1,
    'groupId': groupId,
    'adminPeerId': adminPeerId,
    'permissions': permissions,
    'expiresAtMs': expiresAtMs,
    'delegationVersion': delegationVersion,
    'protectedPeerIds': protectedPeerIds,
    'ownerSigningPub': base64Encode(publicKey.bytes),
    'ownerSig': base64Encode(signature.bytes),
  };
}

Chat _groupChat() => Chat(
  peerId: _groupId,
  name: 'Group',
  isGroup: true,
  memberPeerIds: <String>[_owner, _local, 'member-peer'],
  ownerPeerId: _owner,
);

IncomingGroupMembersPayload _payload({
  required String action,
  required List<String> members,
  required String ownerPeerId,
  List<String> adminPeerIds = const <String>[],
  List<String> changedPeerIds = const <String>[],
  Map<String, dynamic> raw = const <String, dynamic>{},
}) => IncomingGroupMembersPayload(
  groupId: _groupId,
  groupName: 'Group',
  ownerPeerId: ownerPeerId,
  action: action,
  memberPeerIds: members,
  adminPeerIds: adminPeerIds,
  changedPeerIds: changedPeerIds,
  avatarBlobId: null,
  avatarMimeType: null,
  avatarUpdatedAtMs: null,
  raw: raw,
);

Future<void> _apply(
  Map<String, Chat> chats, {
  required String sourcePeerId,
  required IncomingGroupMembersPayload payload,
  String localPeerId = _local,
  void Function(Chat chat)? onPersist,
  Future<void> Function(Chat chat)? publishDelegations,
  Future<List<Map<String, dynamic>>> Function({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  })?
  issueRelayGroupAdminDelegations,
  String Function({
    required Chat groupChat,
    required String action,
    required List<String> changedPeerIds,
  })?
  encodeGroupMembersPayload,
  Future<void> Function(
    String peerId, {
    required String kind,
    required String text,
  })?
  sendControlMessage,
  Future<void> Function(
    ChatMessage msg, {
    required IncomingGroupMembersPayload payload,
  })?
  onLeave,
}) {
  return ChatGroupContentInboundHandler().handleIncomingGroupMembersUpdate(
    ChatMessage(
      id: 'control-1',
      peerId: sourcePeerId,
      senderPeerId: sourcePeerId,
      kind: 'groupMembers',
      text: 'ignored',
    ),
    payload: payload,
    normalizePayload: (_) => null,
    isGroupDeleted: (_) => false,
    restoreDeletedGroup: (_) async {},
    chats: chats,
    knownGroupOwnerPeerId: (groupId) => groupId == _groupId ? _owner : null,
    knownGroupAdminPeerIds: (_) =>
        chats[_groupId]?.adminPeerIds ?? const <String>[],
    localPeerId: localPeerId,
    publishAdminDelegations: publishDelegations ?? (_) async {},
    issueRelayGroupAdminDelegations:
        issueRelayGroupAdminDelegations ??
        ({
          required groupId,
          required ownerPeerId,
          required adminPeerIds,
          required delegationVersion,
        }) async => <Map<String, dynamic>>[],
    encodeGroupMembersPayload:
        encodeGroupMembersPayload ??
        ({required groupChat, required action, required changedPeerIds}) => '',
    sendControlMessage:
        sendControlMessage ?? (peerId, {required kind, required text}) async {},
    persistChatSummary: (chat) async => onPersist?.call(chat),
    saveGroupAvatarBytes:
        ({
          required groupChat,
          required bytes,
          required mimeType,
          required updatedAtMs,
        }) async {},
    downloadBlob: (_) => throw UnimplementedError(),
    decryptGroupBytes: ({required groupId, required encryptedBytes}) async =>
        Uint8List(0),
    handleIncomingGroupLeave: onLeave ?? (msg, {required payload}) async {},
    notifyMessageUpdated: (_) {},
  );
}

void main() {
  test(
    'admin removal persists the exact roster on the removed device',
    () async {
      final chat = _groupChat()..adminPeerIds = ['member-peer'];
      final chats = {_groupId: chat};
      Chat? persisted;
      for (final action in ['group_remove_member', 'add']) {
        await _apply(
          chats,
          sourcePeerId: 'member-peer',
          payload: _payload(
            action: action,
            members: [_owner, 'member-peer', 'other'],
            ownerPeerId: _owner,
            changedPeerIds: [action == 'add' ? 'other' : _local],
          ),
          onPersist: (chat) => persisted = Chat.fromJson(chat.toJson()),
        );
        expect(
          persisted!.memberPeerIds,
          unorderedEquals([_owner, 'member-peer', 'other']),
        );
      }
    },
  );

  test(
    'only a matching direct owner reply can repair a stale local roster',
    () async {
      final chat = _groupChat();
      final chats = {_groupId: chat};
      const nonce = 'd761b4ce-e47f-4369-a8d7-ea99f49ee2bd';
      final probe = _payload(
        action: 'check_self',
        members: [],
        ownerPeerId: _owner,
        raw: {'nonce': nonce},
      );
      String? response;
      await _apply(
        {
          _groupId: _groupChat()..memberPeerIds = [_owner, 'member-peer'],
        },
        sourcePeerId: _local,
        localPeerId: _owner,
        payload: probe,
        sendControlMessage: (peer, {required kind, required text}) async {
          expect(peer, _local);
          expect(kind, 'groupMembers');
          response = text;
        },
      );
      expect(response, contains('self_absent'));
      expect(response, isNot(contains('member-peer')));
      final reply = _payload(
        action: 'self_absent',
        members: [],
        ownerPeerId: _owner,
        raw: {'nonce': nonce},
      );
      await _apply(chats, sourcePeerId: _owner, payload: reply);
      expect(chat.memberPeerIds, contains(_local));
      chat.membershipCheck = (
        members: chat.memberPeerIds,
        nonce: nonce,
        expires: DateTime.now().add(const Duration(minutes: 1)),
      );
      await _apply(chats, sourcePeerId: 'member-peer', payload: reply);
      expect(chat.memberPeerIds, contains(_local));
      chat.memberPeerIds = [...chat.memberPeerIds];
      await _apply(chats, sourcePeerId: _owner, payload: reply);
      expect(chat.memberPeerIds, contains(_local));
      chat.membershipCheck = (
        members: chat.memberPeerIds,
        nonce: nonce,
        expires: DateTime.now().add(const Duration(minutes: 1)),
      );
      await _apply(chats, sourcePeerId: _owner, payload: reply);
      expect(chat.memberPeerIds, [_owner, 'member-peer']);
      expect(chat.membershipCheck, isNull);
    },
  );
  for (final secure in [false, true]) {
    for (final fail in [false, true]) {
      test(
        'group notification secure=$secure failure=$fail preserves identity and commit',
        () async {
          final handler = ChatGroupContentInboundHandler();
          final chat = _groupChat();
          final chats = <String, Chat>{_groupId: chat};
          final records = <String>[];
          final logger = DiagnosticLogger(
            console: (_) {},
            file: records.add,
            enabled: (_) => true,
          );
          final context = logger.context();
          var committed = false;
          var notified = false;
          final msg = ChatMessage(
            id: 'envelope-private',
            peerId: _groupId,
            senderPeerId: _owner,
            text: 'private-content',
          );
          Future<void> append(String peerId, Message message) async {
            expect(peerId, _groupId);
            expect(message.senderPeerId, _owner);
            committed = true;
          }

          Future<void> notify({
            required String fromPeerId,
            required String message,
            required int badgeCount,
            String? chatId,
            String? messageId,
            String? senderPeerId,
            String? groupTitle,
          }) async {
            expect(committed, isTrue);
            expect(chatId, _groupId);
            expect(messageId, secure ? msg.id : 'committed-private');
            expect(senderPeerId, _owner);
            expect(groupTitle, 'Group');
            expect(message, 'private-content');
            expect(badgeCount, 1);
            notified = true;
            if (fail) throw TimeoutException('private-error');
          }

          await context.run(() async {
            if (secure) {
              await handler.handleIncomingGroupSecureMessage(
                msg,
                payload: const IncomingGroupSecurePayload(
                  groupId: _groupId,
                  raw: {},
                ),
                normalizePayload: (_) => null,
                isGroupDeleted: (_) => false,
                shouldRestoreDeletedGroup: (_) => false,
                restoreDeletedGroup: (_) async {},
                decryptGroupText: (_) async => 'private-content',
                handleGroupSecureDecryptFailed:
                    ({
                      required groupId,
                      required sourcePeerId,
                      required messageId,
                    }) async => throw StateError('unexpected decrypt failure'),
                chats: chats,
                localPeerId: _local,
                decodeIncomingBlobRefPayload: (_) => null,
                handleIncomingGroupBlobRef:
                    (
                      _, {
                      required groupId,
                      required groupChat,
                      required existingGroupChat,
                      required blobRef,
                      required notificationSenderLabel,
                    }) async {},
                persistChatSummary: (_) async {},
                appendMessage: append,
                notifyMessageUpdated: (_) {},
                notifyNewMessage: (_) {},
                unreadMessagesCount: () => 1,
                showMessageNotification: notify,
              );
            } else {
              await handler.handleIncomingGroupMessage(
                msg,
                payload: const IncomingGroupMessagePayload(
                  groupId: _groupId,
                  groupMessageId: 'committed-private',
                  text: 'private-content',
                  groupName: 'Group',
                  memberPeerIds: [_owner, _local],
                  ownerPeerId: _owner,
                  raw: {},
                ),
                normalizePayload: (_) => null,
                isGroupDeleted: (_) => false,
                restoreDeletedGroup: (_) async {},
                chats: chats,
                localPeerId: _local,
                decodeIncomingBlobRefPayload: (_) => null,
                handleIncomingGroupBlobRef:
                    (
                      _, {
                      required groupId,
                      required groupChat,
                      required existingGroupChat,
                      required blobRef,
                      required notificationSenderLabel,
                    }) async {},
                persistChatSummary: (_) async {},
                appendMessage: append,
                notifyMessageUpdated: (_) {},
                notifyNewMessage: (_) {},
                unreadMessagesCount: () => 1,
                showMessageNotification: notify,
              );
            }
          });
          expect(notified, isTrue);
          final events = records
              .map((line) => jsonDecode(line) as Map<String, dynamic>)
              .where(
                (event) => event['event_code'] == 'CHAT_NOTIFICATION_DISPATCH',
              )
              .toList();
          expect(events.map((event) => event['result']), [
            'start',
            fail ? 'failed' : 'success',
          ]);
          expect(events.last['reason_code'], fail ? 'network_timeout' : 'none');
          expect(
            events.every(
              (event) => event['operation_id'] == context.operationId,
            ),
            isTrue,
          );
          for (final secret in [
            'private-content',
            'private-error',
            _groupId,
            _owner,
            'envelope-private',
            'committed-private',
          ]) {
            expect(records.join(), isNot(contains(secret)));
          }
        },
      );
    }
  }

  test('known owner can apply an add membership mutation', () async {
    final chats = <String, Chat>{_groupId: _groupChat()};
    var persisted = 0;

    await _apply(
      chats,
      sourcePeerId: _owner,
      payload: _payload(
        action: 'add',
        ownerPeerId: _owner,
        members: <String>[_owner, _local, 'member-peer', 'new-peer'],
        changedPeerIds: const <String>['new-peer'],
      ),
      onPersist: (_) => persisted++,
    );

    expect(chats[_groupId]!.memberPeerIds, contains('new-peer'));
    expect(chats[_groupId]!.ownerPeerId, _owner);
    expect(persisted, 1);
  });

  test('known owner can apply a remove membership mutation', () async {
    final chats = <String, Chat>{_groupId: _groupChat()};

    await _apply(
      chats,
      sourcePeerId: _owner,
      payload: _payload(
        action: 'remove',
        ownerPeerId: _owner,
        members: <String>[_owner, _local],
        changedPeerIds: const <String>['member-peer'],
      ),
    );

    expect(chats[_groupId]!.memberPeerIds, isNot(contains('member-peer')));
    expect(chats[_groupId]!.ownerPeerId, _owner);
  });

  test(
    'signed group_remove_member removes only a regular participant',
    () async {
      final chats = <String, Chat>{_groupId: _groupChat()};

      await _apply(
        chats,
        sourcePeerId: _owner,
        payload: _payload(
          action: 'group_remove_member',
          ownerPeerId: _owner,
          members: <String>[_owner, _local],
          changedPeerIds: const <String>['member-peer'],
        ),
      );

      expect(chats[_groupId]!.memberPeerIds, isNot(contains('member-peer')));
      expect(chats[_groupId]!.memberPeerIds, contains(_owner));
    },
  );

  test('ordinary member cannot mutate membership', () async {
    final chats = <String, Chat>{_groupId: _groupChat()};
    var persisted = 0;

    await _apply(
      chats,
      sourcePeerId: 'member-peer',
      localPeerId: _owner,
      payload: _payload(
        action: 'remove',
        ownerPeerId: _owner,
        members: <String>[_owner, _local, 'member-peer'],
        changedPeerIds: const <String>['new-peer'],
      ),
      onPersist: (_) => persisted++,
    );

    expect(chats[_groupId]!.memberPeerIds, isNot(contains('new-peer')));
    expect(persisted, 0);
  });

  test(
    'delegated invite learns moderator from owner and requests its current key',
    () async {
      const inviter = 'member-peer';
      final chats = <String, Chat>{};
      final token = await _validDelegation(
        groupId: _groupId,
        adminPeerId: inviter,
        delegationVersion: 2,
      );
      var requested = false;
      await const ChatGroupControlInboundHandler().handleInvite(
        ChatMessage(
          id: 'invite',
          peerId: inviter,
          senderPeerId: inviter,
          text: '',
        ),
        payload: IncomingGroupInvitePayload(
          groupId: _groupId,
          groupName: 'Group',
          memberPeerIds: [_owner, inviter, _local],
          ownerPeerId: _owner,
          raw: {
            'adminDelegation': token,
            'adminPeerIds': [inviter],
            'delegationVersion': 2,
          },
        ),
        normalizePayload: (_) => null,
        isGroupDeleted: (_) => false,
        restoreDeletedGroup: (_) async {},
        chats: chats,
        appendMessage: (_, _) async {},
        notifyMessageUpdated: (_) {},
        localPeerId: _local,
        requestInviter: (chat, peer) async {
          expect(chat.ownerPeerId, _owner);
          expect(peer, inviter);
          requested = true;
        },
      );
      expect(requested, isTrue);
      expect(chats[_groupId]!.isAdmin(inviter), isFalse);
      final confirmation = _payload(
        action: 'confirm_inviter',
        members: [_owner, inviter, _local],
        ownerPeerId: _owner,
        adminPeerIds: [inviter],
        changedPeerIds: [inviter],
        raw: {'delegationVersion': 2},
      );
      final controls = <String>[];
      for (final source in [inviter, _owner]) {
        await _apply(
          chats,
          sourcePeerId: source,
          payload: confirmation,
          sendControlMessage: (peer, {required kind, required text}) async {
            expect(peer, inviter);
            controls.add(kind);
          },
        );
        expect(chats[_groupId]!.isAdmin(inviter), source == _owner);
      }
      expect(controls, ['groupKeyRequest']);
      await _apply(
        chats,
        sourcePeerId: inviter,
        payload: _payload(
          action: 'group_remove_member',
          members: [_owner, inviter],
          ownerPeerId: _owner,
          changedPeerIds: [_local],
        ),
      );
      expect(chats[_groupId]!.memberPeerIds, isNot(contains(_local)));
    },
  );

  test('owner answers an authorized delegation request', () async {
    final chats = <String, Chat>{
      _groupId: _groupChat()..adminPeerIds = <String>['member-peer'],
    };
    String? sentPeerId;
    String? sentKind;
    String? sentPayload;
    var published = false;

    await _apply(
      chats,
      sourcePeerId: 'member-peer',
      localPeerId: _owner,
      publishDelegations: (_) async {
        published = true;
      },
      payload: _payload(
        action: 'delegation_request',
        ownerPeerId: _owner,
        members: <String>[_owner, _local, 'member-peer'],
      ),
      issueRelayGroupAdminDelegations:
          ({
            required groupId,
            required ownerPeerId,
            required adminPeerIds,
            required delegationVersion,
          }) async => <Map<String, dynamic>>[
            <String, dynamic>{'adminPeerId': 'member-peer', 'token': 'token'},
          ],
      encodeGroupMembersPayload:
          ({required groupChat, required action, required changedPeerIds}) {
            expect(action, 'delegation_response');
            expect(changedPeerIds, <String>['member-peer']);
            return 'response';
          },
      sendControlMessage: (peerId, {required kind, required text}) async {
        sentPeerId = peerId;
        sentKind = kind;
        expect(published, isTrue);
        sentPayload = text;
      },
    );

    expect(chats[_groupId]!.adminDelegations['member-peer']!['token'], 'token');
    expect(sentPeerId, 'member-peer');
    expect(sentKind, 'groupMembers');
    expect(sentPayload, 'response');
  });

  test('incomplete membership update cannot create an empty group', () async {
    final chats = <String, Chat>{};

    await _apply(
      chats,
      sourcePeerId: _owner,
      payload: _payload(
        action: 'add',
        ownerPeerId: _owner,
        members: const <String>[],
        changedPeerIds: const <String>['new-peer'],
      ),
    );

    expect(chats, isEmpty);
  });

  test('only the known owner can assign group administrators', () async {
    final chats = <String, Chat>{_groupId: _groupChat()};

    await _apply(
      chats,
      sourcePeerId: _owner,
      payload: _payload(
        action: 'set_admin',
        ownerPeerId: _owner,
        members: <String>[_owner, _local, 'member-peer'],
        adminPeerIds: const <String>['member-peer', 'outside-peer', _owner],
        changedPeerIds: const <String>['member-peer'],
      ),
    );

    expect(chats[_groupId]!.adminPeerIds, const <String>['member-peer']);

    await _apply(
      chats,
      sourcePeerId: 'member-peer',
      payload: _payload(
        action: 'set_admin',
        ownerPeerId: _owner,
        members: <String>[_owner, _local, 'member-peer'],
        adminPeerIds: const <String>[_local],
      ),
    );

    expect(chats[_groupId]!.adminPeerIds, const <String>['member-peer']);
  });

  test(
    'same-version owner control fills delegation missed by push state',
    () async {
      final chats = <String, Chat>{
        _groupId: _groupChat()
          ..adminPeerIds = <String>[_local]
          ..delegationVersion = 7,
      };
      final token = await _validDelegation(
        groupId: _groupId,
        adminPeerId: _local,
        delegationVersion: 7,
      );

      await _apply(
        chats,
        sourcePeerId: _owner,
        payload: _payload(
          action: 'set_admin',
          ownerPeerId: _owner,
          members: <String>[_owner, _local, 'member-peer'],
          adminPeerIds: const <String>[_local],
          raw: <String, dynamic>{
            'delegationVersion': 7,
            'adminDelegations': <String, dynamic>{_local: token},
          },
        ),
      );

      expect(chats[_groupId]!.adminDelegations[_local], token);
    },
  );

  test(
    'signed owner renewal replaces an expired token at the same role version',
    () async {
      final chat = _groupChat()
        ..adminPeerIds = [_local]
        ..delegationVersion = 7
        ..adminDelegations = {
          _local: {'expiresAtMs': 1},
        };
      final fresh = await _validDelegation(
        groupId: _groupId,
        adminPeerId: _local,
        delegationVersion: 7,
      );
      await _apply(
        {_groupId: chat},
        sourcePeerId: _owner,
        payload: _payload(
          action: 'delegation_response',
          ownerPeerId: _owner,
          members: chat.memberPeerIds,
          adminPeerIds: [_local],
          raw: {
            'delegationVersion': 7,
            'adminDelegations': {_local: fresh},
          },
        ),
      );
      expect(chat.adminDelegations[_local], fresh);
    },
  );

  test('older delegation version cannot replace local delegation', () async {
    final currentToken = <String, dynamic>{'delegationVersion': 7};
    final chats = <String, Chat>{
      _groupId: _groupChat()
        ..adminPeerIds = <String>[_local]
        ..delegationVersion = 7
        ..adminDelegations = <String, Map<String, dynamic>>{
          _local: currentToken,
        },
    };

    await _apply(
      chats,
      sourcePeerId: _owner,
      payload: _payload(
        action: 'set_admin',
        ownerPeerId: _owner,
        members: <String>[_owner, _local, 'member-peer'],
        adminPeerIds: const <String>[_local],
        raw: <String, dynamic>{
          'delegationVersion': 6,
          'adminDelegations': <String, dynamic>{_local: <String, dynamic>{}},
        },
      ),
    );

    expect(chats[_groupId]!.delegationVersion, 7);
    expect(chats[_groupId]!.adminDelegations[_local], currentToken);
  });

  test('forged owner or admin metadata cannot authorize a member', () async {
    final chats = <String, Chat>{_groupId: _groupChat()};
    var persisted = 0;

    await _apply(
      chats,
      sourcePeerId: 'member-peer',
      payload: _payload(
        action: 'add',
        ownerPeerId: 'member-peer',
        members: <String>[_owner, _local, 'member-peer', 'attacker-peer'],
        changedPeerIds: const <String>['attacker-peer'],
        raw: const <String, dynamic>{
          'ownerPeerId': 'member-peer',
          'adminPeerIds': <String>['member-peer'],
        },
      ),
      onPersist: (_) => persisted++,
    );

    expect(chats[_groupId]!.memberPeerIds, isNot(contains('attacker-peer')));
    expect(chats[_groupId]!.ownerPeerId, _owner);
    expect(persisted, 0);
  });

  test('legacy leave remains a separate member-originated flow', () async {
    final chats = <String, Chat>{_groupId: _groupChat()};
    var leaves = 0;

    await _apply(
      chats,
      sourcePeerId: 'member-peer',
      payload: _payload(
        action: 'leave',
        ownerPeerId: 'member-peer',
        members: const <String>[],
      ),
      onLeave: (_, {required payload}) async => leaves++,
    );

    expect(leaves, 1);
  });

  test(
    'known admin can add a participant but cannot remove another admin',
    () async {
      final chats = <String, Chat>{
        _groupId: _groupChat()
          ..adminPeerIds = <String>['admin-peer', 'member-peer'],
      };

      await _apply(
        chats,
        sourcePeerId: 'admin-peer',
        payload: _payload(
          action: 'add',
          ownerPeerId: _owner,
          members: <String>[
            _owner,
            _local,
            'member-peer',
            'admin-peer',
            'new-peer',
          ],
        ),
      );
      expect(chats[_groupId]!.memberPeerIds, contains('new-peer'));

      await _apply(
        chats,
        sourcePeerId: 'admin-peer',
        payload: _payload(
          action: 'remove',
          ownerPeerId: _owner,
          members: <String>[_owner, _local, 'admin-peer', 'new-peer'],
        ),
      );
      expect(chats[_groupId]!.memberPeerIds, contains('member-peer'));

      await _apply(
        chats,
        sourcePeerId: 'admin-peer',
        payload: _payload(
          action: 'group_remove_member',
          ownerPeerId: _owner,
          members: <String>[_local, 'admin-peer', 'new-peer'],
          changedPeerIds: const <String>[_owner],
        ),
      );
      expect(chats[_groupId]!.memberPeerIds, contains(_owner));
    },
  );
  test(
    'new avatar revision replaces existing group avatar despite clock skew',
    () async {
      final chat = _groupChat()
        ..avatarPath = 'media:v2:old'
        ..avatarUpdatedAtMs = 4102444800000
        ..avatarRevision = 1;
      final chats = <String, Chat>{_groupId: chat};
      var saved = 0;

      await ChatGroupContentInboundHandler().handleIncomingGroupMembersUpdate(
        ChatMessage(
          id: 'avatar-control-2',
          peerId: _owner,
          senderPeerId: _owner,
          text: 'ignored',
        ),
        payload: IncomingGroupMembersPayload(
          groupId: _groupId,
          groupName: 'Group',
          ownerPeerId: _owner,
          action: 'avatar',
          memberPeerIds: chat.memberPeerIds,
          adminPeerIds: const <String>[],
          changedPeerIds: const <String>[],
          avatarBlobId: 'blob-new',
          avatarMimeType: 'image/png',
          avatarUpdatedAtMs: 1000,
          avatarRevision: 2,
          raw: const <String, dynamic>{},
        ),
        normalizePayload: (_) => null,
        isGroupDeleted: (_) => false,
        restoreDeletedGroup: (_) async {},
        chats: chats,
        knownGroupOwnerPeerId: (_) => _owner,
        knownGroupAdminPeerIds: (_) => const <String>[],
        localPeerId: _local,
        publishAdminDelegations: (_) async {},
        issueRelayGroupAdminDelegations:
            ({
              required groupId,
              required ownerPeerId,
              required adminPeerIds,
              required delegationVersion,
            }) async => <Map<String, dynamic>>[],
        encodeGroupMembersPayload:
            ({required groupChat, required action, required changedPeerIds}) =>
                '',
        sendControlMessage: (peerId, {required kind, required text}) async {},
        persistChatSummary: (_) async {},
        saveGroupAvatarBytes:
            ({
              required groupChat,
              required bytes,
              required mimeType,
              required updatedAtMs,
            }) async {
              saved++;
              expect(groupChat.avatarRevision, 2);
              groupChat.avatarPath = 'media:v2:new';
              groupChat.avatarUpdatedAtMs = updatedAtMs;
            },
        downloadBlob: (_) async => RelayBlobDownload(
          id: 'blob-new',
          fileName: 'avatar.png',
          mimeType: 'image/png',
          sizeBytes: 3,
          payload: Uint8List.fromList(<int>[1, 2, 3]),
        ),
        decryptGroupBytes:
            ({required groupId, required encryptedBytes}) async =>
                encryptedBytes,
        handleIncomingGroupLeave: (msg, {required payload}) async {},
        notifyMessageUpdated: (_) {},
      );

      expect(saved, 1);
      expect(chat.avatarPath, 'media:v2:new');
      expect(chat.avatarRevision, 2);
    },
  );
}
