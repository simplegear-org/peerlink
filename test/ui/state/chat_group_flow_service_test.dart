import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_group_service.dart';
import 'package:peerlink/features/chat/application/chat_group_outbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_inbound_classifier.dart';
import 'package:peerlink/features/chat/application/chat_media_outbound_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';

class _MemoryGroupKeyStore implements GroupKeyStore {
  final Map<String, dynamic> data = <String, dynamic>{};

  @override
  Iterable<String> get keys => data.keys;

  @override
  dynamic get(String key) => data[key];

  @override
  Future<void> put(String key, dynamic value) async {
    data[key] = value;
  }

  @override
  Future<void> putAll(Map<String, dynamic> values) async {
    data.addAll(values);
  }

  @override
  Future<void> delete(String key) async {
    data.remove(key);
  }
}

class _FakeStorageService extends Fake implements StorageService {}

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

class _FakeNodeFacade extends Fake implements ChatRuntimeApi {
  int uploadCount = 0;
  int payloadCount = 0;
  String localPeerId = 'owner-peer';
  final List<({String peerId, String kind})> controls = [];
  final controlTexts = <String>[];
  final List<({String peerId, Map<String, dynamic>? data})> pushes = [];
  final List<String?> directPushNotificationTypes = [];
  final List<String> groupPushMessageIds = [];
  final List<String?> groupPushNotificationTypes = [];
  final List<
    ({ChatPayloadTargetKind targetKind, String targetId, String messageId})
  >
  discardedPendingPayloads = [];
  final List<
    ({
      String groupId,
      String ownerPeerId,
      List<String> memberPeerIds,
      String? memberAction,
      Map<String, dynamic>? adminDelegation,
    })
  >
  groupMemberUpdates = [];
  Object? groupMemberUpdateError;
  Completer<void>? controlMessageGate;
  Completer<void>? directPushGate;
  void Function(String peerId, String kind)? onControlMessageSent;
  ChatSendReceipt sendPayloadReceipt = ChatSendReceipt.empty;
  ChatSendReceipt? groupSendPayloadReceipt;
  RelayGroupMembershipRejected? membershipRejection;
  ChatSendReceipt? directSendPayloadReceipt;

  @override
  String get peerId => localPeerId;

  @override
  Future<List<Map<String, dynamic>>> issueRelayGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  }) async => adminPeerIds
      .map(
        (peerId) => <String, dynamic>{
          'adminPeerId': peerId,
          'delegationVersion': delegationVersion,
        },
      )
      .toList(growable: false);

  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    controls.add((peerId: peerId, kind: kind));
    controlTexts.add(text);
    onControlMessageSent?.call(peerId, kind);
    await controlMessageGate?.future;
  }

  @override
  Future<void> sendDirectPushEvent({
    required String directPeerId,
    required String messageId,
    List<String>? relayServers,
    String? notificationType,
    String? relayServerId,
    String? relayScopeKind,
    String? relayBlobId,
    String? relayMessageId,
    Map<String, dynamic>? data,
  }) async {
    pushes.add((peerId: directPeerId, data: data));
    directPushNotificationTypes.add(notificationType);
    await directPushGate?.future;
  }

  @override
  Future<String> uploadBlob({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async {
    uploadCount++;
    return blobId ?? 'blob:test';
  }

  @override
  Future<ChatSendReceipt> sendPayload(
    String targetId, {
    ChatPayloadTargetKind targetKind = ChatPayloadTargetKind.direct,
    List<String>? recipients,
    required String text,
    String kind = 'text',
    String? messageId,
    String? fileName,
    String? mimeType,
    String? transferId,
    int? totalBytes,
    String? replyToMessageId,
    String? replyToSenderPeerId,
    String? replyToSenderLabel,
    String? replyToTextPreview,
    String? replyToKind,
  }) async {
    payloadCount++;
    if (targetKind == ChatPayloadTargetKind.group) {
      if (membershipRejection != null) throw membershipRejection!;
      return groupSendPayloadReceipt ?? sendPayloadReceipt;
    }
    if (targetKind == ChatPayloadTargetKind.direct) {
      return directSendPayloadReceipt ?? sendPayloadReceipt;
    }
    return sendPayloadReceipt;
  }

  @override
  Future<void> updateRelayGroupMembers({
    required String groupId,
    required String ownerPeerId,
    required List<String> memberPeerIds,
    int? delegationVersion,
    List<String> adminPeerIds = const <String>[],
    String? memberAction,
    List<String> changedPeerIds = const <String>[],
    Map<String, dynamic>? adminDelegation,
    bool requireConfirmation = false,
  }) async {
    final error = groupMemberUpdateError;
    if (error != null) throw error;
    groupMemberUpdates.add((
      groupId: groupId,
      ownerPeerId: ownerPeerId,
      memberPeerIds: memberPeerIds,
      memberAction: memberAction,
      adminDelegation: adminDelegation,
    ));
  }

  @override
  Future<void> sendGroupPushEvent({
    required String groupId,
    required String messageId,
    required List<String> recipientUserIds,
    List<String>? relayServers,
    String? notificationType,
    String? relayServerId,
    String? relayScopeKind,
    String? relayBlobId,
    String? relayMessageId,
    int? keyVersion,
  }) async {
    groupPushMessageIds.add(messageId);
    groupPushNotificationTypes.add(notificationType);
  }

  @override
  Future<void> discardPendingPayload({
    required ChatPayloadTargetKind targetKind,
    required String targetId,
    required String messageId,
  }) async {
    discardedPendingPayloads.add((
      targetKind: targetKind,
      targetId: targetId,
      messageId: messageId,
    ));
  }
}

void main() {
  late _FakeNodeFacade facade;
  late ChatGroupFlowService service;
  late GroupKeyService groupKeys;
  late _MemoryGroupKeyStore groupKeyStore;

  setUp(() {
    facade = _FakeNodeFacade();
    groupKeyStore = _MemoryGroupKeyStore();
    groupKeys = GroupKeyService(groupKeyStore);
    service = ChatGroupFlowService(
      facade: facade,
      groupKeyService: groupKeys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => facade.peerId,
      ),
      nextLocalMessageId: () => 'm1',
      delegationRecoveryTimeout: const Duration(milliseconds: 5),
    );
  });

  Chat groupChat() => Chat(
    peerId: 'group:1',
    name: 'Group',
    isGroup: true,
    memberPeerIds: const <String>['owner-peer', 'peer-a', 'peer-b'],
    ownerPeerId: 'owner-peer',
  );

  group('bounded group key recovery', () {
    late DateTime now;
    late List<String> logs;
    late DiagnosticContext context;
    setUp(() {
      now = DateTime.utc(2026, 10, 31);
      logs = [];
      context = DiagnosticLogger(
        console: logs.add,
        file: logs.add,
        enabled: (_) => true,
      ).context();
      facade.localPeerId = 'peer-a';
      service = ChatGroupFlowService(
        facade: facade,
        groupKeyService: groupKeys,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        ),
        nextLocalMessageId: () => 'm1',
        now: () => now,
        diagnostic: context,
      );
    });
    test(
      'many failed messages coalesce to one request and silent wake',
      () async {
        final chat = groupChat();
        expect(
          await service.requestCurrentGroupKey(
            chat,
            failedMessageId: 'PRIVATE_FAILED_CANARY',
          ),
          true,
        );
        for (var i = 0; i < 100; i++) {
          expect(
            await service.requestCurrentGroupKey(
              chat,
              failedMessageId: 'different-$i',
            ),
            false,
          );
        }
        expect(facade.controls.length, 1);
        expect(facade.pushes.length, 1);
        expect(facade.directPushNotificationTypes, [isNull]);
        expect(groupKeyStore.data, isEmpty);
        final events = logs.map(jsonDecode).cast<Map>();
        expect(
          events
              .where((e) => e['reason_code'] == 'group_recovery_cooldown')
              .length,
          2,
        );
        // The test sink intentionally receives each event once for console and file.
        expect(jsonEncode(logs), isNot(contains('PRIVATE_FAILED_CANARY')));
        expect(jsonEncode(logs), isNot(contains('owner-peer')));
        expect(jsonEncode(logs), contains(context.operationId));
        expect(jsonEncode(logs), contains('GROUP_CONTROL_WAKE'));
      },
    );
    test('backoff, finite window budget and eventual new window', () async {
      final chat = groupChat();
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '1'),
        true,
      );
      now = now.add(const Duration(seconds: 29));
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '2'),
        false,
      );
      now = now.add(const Duration(seconds: 1));
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '3'),
        true,
      );
      now = now.add(const Duration(seconds: 59));
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '4'),
        false,
      );
      now = now.add(const Duration(seconds: 1));
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '5'),
        true,
      );
      now = now.add(const Duration(minutes: 5));
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '6'),
        false,
      );
      expect(facade.controls.length, 3);
      expect(jsonEncode(logs), contains('group_recovery_budget_exhausted'));
      now = now.add(const Duration(minutes: 15));
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: '7'),
        true,
      );
      expect(facade.controls.length, 4);
    });
    test(
      'simultaneous exact versions share one budget without starving later versions',
      () async {
        final chat = groupChat();
        Future<bool> request(int version) => service.requestCurrentGroupKey(
          chat,
          failedMessageId: 'private-message-$version',
          requestedKeyVersion: version,
        );
        expect(await request(1), isTrue);
        for (final version in [1, 3, 5, 7, 3, 7]) {
          expect(await request(version), isFalse);
        }
        now = now.add(const Duration(seconds: 30));
        expect(await request(1), isTrue);
        now = now.add(const Duration(seconds: 60));
        expect(await request(1), isTrue);
        now = now.add(const Duration(minutes: 3));
        expect(await request(1), isFalse);
        now = now.add(const Duration(minutes: 15));
        expect(await request(1), isTrue);
        final codec = ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        );
        final requests = facade.controlTexts
            .map(codec.decodeGroupKeyRequestPayload)
            .toList();
        expect(requests.map((request) => request?['requestedKeyVersion']), [
          1,
          3,
          5,
          7,
        ]);
        expect(
          requests.every((request) => request?['currentKeyVersion'] == null),
          isTrue,
        );
        expect(jsonEncode(logs), isNot(contains('private-message')));
      },
    );
    test('concurrent failures do not enqueue another control', () async {
      facade.controlMessageGate = Completer<void>();
      final first = service.requestCurrentGroupKey(
        groupChat(),
        failedMessageId: '1',
      );
      expect(
        await service.requestCurrentGroupKey(groupChat(), failedMessageId: '2'),
        false,
      );
      expect(facade.controls.length, 1);
      facade.controlMessageGate!.complete();
      expect(await first, true);
      expect(facade.pushes.length, 1);
      expect(jsonEncode(logs), contains('group_recovery_in_flight'));
    });
    test(
      'failed durable enqueue is classified and respects cooldown',
      () async {
        facade.onControlMessageSent = (_, _) => throw const FileSystemException(
          'PRIVATE_CANARY',
          'PRIVATE_PATH',
          OSError('PRIVATE_OS_ERROR', 28),
        );
        expect(
          await service.requestCurrentGroupKey(
            groupChat(),
            failedMessageId: '1',
          ),
          false,
        );
        expect(
          await service.requestCurrentGroupKey(
            groupChat(),
            failedMessageId: '2',
          ),
          false,
        );
        expect(facade.controls.length, 1);
        expect(facade.pushes, isEmpty);
        expect(jsonEncode(logs), contains('storage_full'));
        expect(jsonEncode(logs), isNot(contains('PRIVATE_')));
        facade.onControlMessageSent = null;
        now = now.add(const Duration(seconds: 30));
        expect(
          await service.requestCurrentGroupKey(
            groupChat(),
            failedMessageId: '3',
          ),
          true,
        );
      },
    );
    test(
      'new key epoch allows recovery without discarding stored keys',
      () async {
        expect(
          await service.requestCurrentGroupKey(
            groupChat(),
            failedMessageId: '1',
          ),
          true,
        );
        await groupKeys.applyIncomingGroupKey(
          groupId: groupChat().peerId,
          groupKeyBase64: base64Encode(List.filled(32, 3)),
          keyVersion: 1,
        );
        final before = Map.of(groupKeyStore.data);
        expect(
          await service.requestCurrentGroupKey(
            groupChat(),
            failedMessageId: '2',
          ),
          true,
        );
        expect(facade.controls.length, 2);
        expect(groupKeyStore.data, before);
      },
    );
    test('failed owner enqueue still reaches the other moderator', () async {
      facade.onControlMessageSent = (peer, _) {
        if (peer == 'owner-peer') throw const SocketException('PRIVATE_CANARY');
      };
      final chat = groupChat()..adminPeerIds = ['peer-b'];
      expect(
        await service.requestCurrentGroupKey(chat, failedMessageId: 'one'),
        false,
      );
      expect(facade.controls.map((c) => c.peerId), ['owner-peer', 'peer-b']);
      expect(facade.pushes.map((p) => p.peerId), ['peer-b']);
      expect(jsonEncode(logs), contains('socket_failure'));
      expect(jsonEncode(logs), isNot(contains('PRIVATE_CANARY')));
    });

    test(
      'owner can sync the sender without another moderator, within cooldown',
      () async {
        facade.localPeerId = 'owner-peer';
        final chat = groupChat();
        final key = await groupKeys.ensureGroupKey(chat.peerId);
        for (var i = 0; i < 2; i++) {
          expect(
            await service.requestCurrentGroupKey(
              chat,
              failedMessageId: 'PRIVATE_ID',
              failedSenderPeerId: 'peer-a',
            ),
            i == 0,
          );
        }
        expect(facade.controls, [(peerId: 'peer-a', kind: 'groupKey')]);
        expect(facade.pushes.single.data?['wakeUpOnly'], true);
        final events = logs
            .map((line) => jsonDecode(line) as Map)
            .where((e) => e['checkpoint'] == 'group_key_sender_sync')
            .toList();
        expect(
          events.map((e) => e['result']),
          containsAll(['start', 'success']),
        );
        expect(
          events.every((e) => e['operation_id'] == context.operationId),
          true,
        );
        for (final secret in [key, 'peer-a', 'PRIVATE_ID']) {
          expect(jsonEncode(logs), isNot(contains(secret)));
        }
      },
    );
    test(
      'new authorized responder is not hidden by the old cooldown',
      () async {
        final chat = groupChat();
        expect(
          await service.requestCurrentGroupKey(chat, failedMessageId: '1'),
          true,
        );
        chat.adminPeerIds = ['peer-b'];
        expect(
          await service.requestCurrentGroupKey(chat, failedMessageId: '2'),
          true,
        );
        expect(facade.controls.map((e) => e.peerId), [
          'owner-peer',
          'owner-peer',
          'peer-b',
        ]);
      },
    );
    test(
      'duplicate key responses keep reliable controls and coalesce wake hints',
      () async {
        facade.localPeerId = 'owner-peer';
        final chat = groupChat();
        final key = base64Encode(List.filled(32, 3));
        await groupKeys.applyIncomingGroupKey(
          groupId: chat.peerId,
          groupKeyBase64: key,
          keyVersion: 1,
        );
        for (var i = 0; i < 20; i++) {
          await service.sendGroupKeyToRecipients(
            chat,
            ['peer-b'],
            groupKeyBase64: key,
            keyVersion: 1,
          );
        }
        expect(facade.controls.length, 20);
        expect(facade.pushes.length, 1);
        expect(jsonEncode(logs), contains('control_wake_cooldown'));
        expect(jsonEncode(logs), isNot(contains(key)));
        now = now.add(const Duration(seconds: 30));
        await service.sendGroupKeyToRecipients(
          chat,
          ['peer-b'],
          groupKeyBase64: key,
          keyVersion: 1,
        );
        expect(facade.pushes.length, 2);
        await groupKeys.applyIncomingGroupKey(
          groupId: chat.peerId,
          groupKeyBase64: key,
          keyVersion: 2,
        );
        await service.sendGroupKeyToRecipients(
          chat,
          ['peer-b'],
          groupKeyBase64: key,
          keyVersion: 2,
        );
        expect(facade.pushes.length, 3);
        expect(
          facade.directPushNotificationTypes.every((t) => t == null),
          true,
        );
      },
    );
    test('concurrent key-response wakes share one in-flight push', () async {
      facade.localPeerId = 'owner-peer';
      facade.directPushGate = Completer<void>();
      final chat = groupChat();
      final key = base64Encode(List.filled(32, 3));
      await groupKeys.applyIncomingGroupKey(
        groupId: chat.peerId,
        groupKeyBase64: key,
        keyVersion: 1,
      );
      final first = service.sendGroupKeyToRecipients(
        chat,
        ['peer-b'],
        groupKeyBase64: key,
        keyVersion: 1,
      );
      await Future<void>.delayed(Duration.zero);
      await service.sendGroupKeyToRecipients(
        chat,
        ['peer-b'],
        groupKeyBase64: key,
        keyVersion: 1,
      );
      expect(facade.controls.length, 2);
      expect(facade.pushes.length, 1);
      expect(jsonEncode(logs), contains('control_wake_in_flight'));
      facade.directPushGate!.complete();
      await first;
    });
    test(
      'inline membership updates retain their individual payload delivery',
      () async {
        final chat = groupChat();
        for (final action in ['add', 'remove']) {
          await service.broadcastGroupMembersUpdate(
            groupChat: chat,
            recipients: ['peer-b'],
            action: action,
            changedPeerIds: ['peer-b'],
          );
        }
        expect(facade.controls.length, 2);
        expect(facade.pushes.length, 2);
        expect(
          facade.pushes.every((p) => p.data?['groupMembers'] != null),
          true,
        );
      },
    );
    test(
      'bounded group state defers overflow and expires idle windows',
      () async {
        Chat chat(int i) => Chat(
          peerId: 'group:$i',
          name: 'PRIVATE_GROUP_CANARY',
          isGroup: true,
          memberPeerIds: ['owner-peer', 'peer-a'],
          ownerPeerId: 'owner-peer',
        );
        for (var i = 0; i < 256; i++) {
          expect(
            await service.requestCurrentGroupKey(chat(i), failedMessageId: '1'),
            true,
          );
        }
        expect(
          await service.requestCurrentGroupKey(chat(257), failedMessageId: '2'),
          false,
        );
        expect(facade.controls.length, 256);
        expect(jsonEncode(logs), contains('bounded_state_limit_exceeded'));
        expect(jsonEncode(logs), isNot(contains('PRIVATE_GROUP_CANARY')));
        now = now.add(const Duration(minutes: 15));
        expect(
          await service.requestCurrentGroupKey(chat(257), failedMessageId: '3'),
          true,
        );
      },
    );
  });

  test(
    'sendGroupKeyToRecipients wakes recipients with legacy direct push',
    () async {
      await groupKeys.applyIncomingGroupKey(
        groupId: groupChat().peerId,
        groupKeyBase64: base64Encode(List.filled(32, 1)),
        keyVersion: 2,
      );
      await service.sendGroupKeyToRecipients(
        groupChat(),
        const <String>['peer-a', 'peer-b'],
        groupKeyBase64: base64Encode(List<int>.filled(32, 1)),
        keyVersion: 2,
      );

      expect(facade.controls.map((item) => item.kind), [
        'groupKey',
        'groupKey',
      ]);
      expect(facade.pushes.map((item) => item.peerId), ['peer-a', 'peer-b']);
      expect(facade.pushes.map((item) => item.data?['type']), [
        'direct_update',
        'direct_update',
      ]);
      expect(facade.pushes.map((item) => item.data?['wakeUpOnly']), [
        true,
        true,
      ]);
      expect(
        facade.pushes.every((item) => item.data?['groupMembers'] == null),
        isTrue,
      );
      expect(facade.directPushNotificationTypes, [isNull, isNull]);
    },
  );

  test('member without owner key does not mint a replacement key', () async {
    facade.localPeerId = 'peer-a';

    expect(
      () => service.ensureGroupKey(groupChat()),
      throwsA(isA<GroupKeyUnavailableException>()),
    );
  });

  test(
    'key recovery requests owner and known administrators silently',
    () async {
      facade.localPeerId = 'peer-a';
      final chat = groupChat()..adminPeerIds = <String>['peer-b'];

      await service.requestCurrentGroupKey(chat, failedMessageId: 'failed-1');

      expect(facade.controls, [
        (peerId: 'owner-peer', kind: 'groupKeyRequest'),
        (peerId: 'peer-b', kind: 'groupKeyRequest'),
      ]);
      expect(facade.pushes.map((item) => item.peerId), [
        'owner-peer',
        'peer-b',
      ]);
      expect(
        facade.pushes.every(
          (item) =>
              item.data?['type'] == 'direct_update' &&
              item.data?['wakeUpOnly'] == true,
        ),
        isTrue,
      );
      expect(facade.directPushNotificationTypes, [isNull, isNull]);
    },
  );

  test('key recovery never creates a replacement key', () async {
    final chat = groupChat();

    final resent = await service.resendCurrentGroupKey(
      chat,
      recipientPeerId: 'peer-a',
    );

    expect(resent, isFalse);
    expect(groupKeys.keyForGroup(chat.peerId), isNull);
    expect(facade.controls, isEmpty);
    expect(facade.pushes, isEmpty);
  });

  test('authorized recovery resends the stored current key', () async {
    final chat = groupChat();
    await groupKeys.ensureGroupKey(chat.peerId);

    final resent = await service.resendCurrentGroupKey(
      chat,
      recipientPeerId: 'peer-a',
    );

    expect(resent, isTrue);
    expect(facade.controls.single, (peerId: 'peer-a', kind: 'groupKey'));
    expect(facade.pushes.single.data?['wakeUpOnly'], isTrue);
    expect(facade.pushes.single.data?['keyVersion'], 1);
  });

  test(
    'key distribution wakes only recipients with an accepted control',
    () async {
      facade.onControlMessageSent = (peer, _) {
        if (peer == 'peer-a') throw StateError('queue unavailable');
      };
      await groupKeys.ensureGroupKey('group:1');
      await service.sendGroupKeyToRecipients(groupChat(), ['peer-a', 'peer-b']);
      expect(facade.controls.map((c) => c.peerId), ['peer-a', 'peer-b']);
      expect(facade.pushes.map((p) => p.peerId), ['peer-b']);
      await expectLater(
        service.resendCurrentGroupKey(groupChat(), recipientPeerId: 'peer-a'),
        throwsStateError,
      );
      expect(facade.pushes.map((p) => p.peerId), ['peer-b']);
    },
  );

  test('group invite wakes the recipient', () async {
    await service.sendGroupInvites(groupChat(), recipients: const ['peer-a']);

    expect(facade.controls.single, (peerId: 'peer-a', kind: 'groupInvite'));
    expect(facade.pushes.single.peerId, 'peer-a');
    expect(facade.pushes.single.data?['groupId'], 'group:1');
    expect(facade.pushes.single.data?['wakeUpOnly'], isTrue);
    expect(facade.directPushNotificationTypes, [isNull]);
  });

  test('group key request payload is classified for owner recovery', () {
    final codec = ChatOutboundCodec(localPeerIdProvider: () => 'peer-a');
    final classifier = ChatInboundClassifier(
      decodeGroupInvitePayload: codec.decodeGroupInvitePayload,
      decodeGroupKeyPayload: codec.decodeGroupKeyPayload,
      decodeGroupDeletePayload: codec.decodeGroupDeletePayload,
      decodeGroupChatDeletePayload: codec.decodeGroupChatDeletePayload,
      decodeGroupMembersPayload: codec.decodeGroupMembersPayload,
      decodeGroupMessagePayload: codec.decodeGroupMessagePayload,
      decodeGroupSecurePayloadRaw: codec.decodeGroupSecurePayloadRaw,
      decodeGroupKeyRequestPayload: codec.decodeGroupKeyRequestPayload,
      decodeDirectBlobRefPayload: codec.decodeDirectBlobRefPayload,
      decodeGroupBlobRefPayload: codec.decodeGroupBlobRefPayload,
      decodeMessageReceiptPayload: codec.decodeMessageReceiptPayload,
      decodeAccountPairRequestPayload: (_) => null,
      decodeAccountPairApprovalPayload: (_) => null,
      decodeAccountPairRejectionPayload: (_) => null,
      decodeAccountMembershipUpdatePayload: (_) => null,
    );

    final text = codec.encodeGroupKeyRequestPayload(
      groupId: 'group:1',
      ownerPeerId: 'owner-peer',
      failedMessageId: 'msg-1',
    );
    final dispatch = classifier.classifyIncomingMessage(
      ChatMessage(id: 'request-1', peerId: 'peer-a', text: text),
    );

    expect(dispatch, isA<IncomingGroupKeyRequestDispatch>());
    final payload = (dispatch as IncomingGroupKeyRequestDispatch).payload;
    expect(payload.groupId, 'group:1');
    expect(payload.ownerPeerId, 'owner-peer');
    expect(payload.requesterPeerId, 'peer-a');
    expect(payload.failedMessageId, 'msg-1');
    expect(payload.currentKeyVersion, isNull);
    for (final value in [0, 12]) {
      final modern = codec.encodeGroupKeyRequestPayload(
        groupId: 'group:1',
        ownerPeerId: 'owner-peer',
        failedMessageId: 'msg-1',
        currentKeyVersion: value,
        failedSenderPeerId: 'peer-b',
      );
      expect(
        classifier.normalizeGroupKeyRequestPayload(modern)!.failedSenderPeerId,
        'peer-b',
      );
      expect(
        classifier.normalizeGroupKeyRequestPayload(modern)!.currentKeyVersion,
        value,
      );
    }
    final raw = codec.decodeGroupKeyRequestPayload(text)!;
    for (final value in [-1, 1.5, '12', GroupKeyService.maxSafeKeyVersion]) {
      final invalid =
          '${ChatOutboundCodec.groupKeyRequestPrefix}${jsonEncode({...raw, 'currentKeyVersion': value})}';
      expect(classifier.normalizeGroupKeyRequestPayload(invalid), isNull);
    }
  });

  test(
    'group outbound does not push when relay store is not confirmed',
    () async {
      final handler = ChatGroupOutboundHandler(
        facade: facade,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        ),
        mediaOutboundService: ChatMediaOutboundService(
          facade: facade,
          relayMediaTransfer: const RelayMediaTransferService(),
        ),
      );
      MessageStatus? status;
      ChatConnectionStatus? connectionStatus;

      await handler.sendMessage(
        groupChat(),
        Message(
          id: 'msg-1',
          peerId: 'group:1',
          text: 'hello',
          incoming: false,
          timestamp: DateTime.fromMillisecondsSinceEpoch(1),
          status: MessageStatus.sending,
        ),

        ensureGroupKey: (_) async => 'key',
        encryptGroupBytes: ({required groupId, required plainBytes}) async =>
            plainBytes,
        encryptGroupText: ({required groupId, required plainText}) async =>
            plainText,
        collectGroupRecipients: (_) => const <String>['peer-a'],
        updateMessageStatusById: (_, _, nextStatus) async {
          status = nextStatus;
        },
        setStatus: (_, nextStatus, {error}) {
          connectionStatus = nextStatus;
        },
      );

      expect(status, MessageStatus.failed);
      expect(connectionStatus, ChatConnectionStatus.error);
      expect(facade.groupPushMessageIds, isEmpty);
    },
  );

  for (final keyLostBeforeUpload in [true, false]) {
    test(
      'key disappears before group upload or encrypted reference: $keyLostBeforeUpload',
      () async {
        facade.localPeerId = 'peer-a';
        final handler = ChatGroupOutboundHandler(
          facade: facade,
          outboundCodec: ChatOutboundCodec(
            localPeerIdProvider: () => facade.peerId,
          ),
          mediaOutboundService: ChatMediaOutboundService(
            facade: facade,
            relayMediaTransfer: const RelayMediaTransferService(),
          ),
        );
        MessageStatus? status;
        await handler.sendMessage(
          groupChat(),
          Message(
            id: 'm',
            peerId: 'group:1',
            text: 'fixture',
            incoming: false,
            timestamp: DateTime.now(),
            status: MessageStatus.sending,
          ),

          ensureGroupKey: (_) async => 'key',
          encryptGroupBytes: ({required groupId, required plainBytes}) async =>
              keyLostBeforeUpload ? null : Uint8List.fromList([1]),
          encryptGroupText: ({required groupId, required plainText}) async =>
              null,
          collectGroupRecipients: (_) => ['owner-peer'],
          updateMessageStatusById: (_, _, value) async {
            status = value;
          },
          setStatus: (_, _, {error}) {},
        );
        expect(status, MessageStatus.failed);
        expect(facade.uploadCount, keyLostBeforeUpload ? 0 : 1);
        expect(facade.payloadCount, 0);
        expect(facade.groupPushMessageIds, isEmpty);
        expect(facade.controls.single.kind, 'groupKeyRequest');
      },
    );
  }

  for (final scenario in [
    'offline',
    'local removal',
    'sender denied',
    'recipient denied',
  ]) {
    test(
      'group text rejects $scenario without direct payload or visible push',
      () async {
        facade.localPeerId = 'peer-a';
        final chat = groupChat();
        if (scenario == 'local removal') {
          chat.memberPeerIds = ['owner-peer', 'peer-b'];
        }
        facade.membershipRejection = switch (scenario) {
          'sender denied' => RelayGroupMembershipRejected.sender(
            RelayWriteReceipt.empty,
          ),
          'recipient denied' => RelayGroupMembershipRejected.recipient(
            RelayWriteReceipt.empty,
          ),
          _ => null,
        };
        facade.groupSendPayloadReceipt = ChatSendReceipt.empty;
        facade.directSendPayloadReceipt = const ChatSendReceipt(
          sent: true,
          relayServers: <String>['https://relay.test'],
        );
        final handler = ChatGroupOutboundHandler(
          facade: facade,
          outboundCodec: ChatOutboundCodec(
            localPeerIdProvider: () => facade.peerId,
          ),
          mediaOutboundService: ChatMediaOutboundService(
            facade: facade,
            relayMediaTransfer: const RelayMediaTransferService(),
          ),
        );
        MessageStatus? status;

        await handler.sendMessage(
          chat,
          Message(
            id: 'msg-fallback',
            peerId: 'group:1',
            text: 'hello',
            incoming: false,
            timestamp: DateTime.fromMillisecondsSinceEpoch(1),
            status: MessageStatus.sending,
          ),
          ensureGroupKey: (_) async => 'key',
          encryptGroupBytes: ({required groupId, required plainBytes}) async =>
              plainBytes,
          encryptGroupText: ({required groupId, required plainText}) async =>
              plainText,
          collectGroupRecipients: (_) => const <String>['peer-a', 'peer-b'],
          updateMessageStatusById: (_, _, nextStatus) async {
            status = nextStatus;
          },
          setStatus: (_, _, {error}) {},
        );

        expect(status, MessageStatus.failed);
        expect(facade.payloadCount, scenario == 'local removal' ? 0 : 1);
        expect(facade.uploadCount, scenario == 'local removal' ? 0 : 1);
        if (scenario == 'local removal') {
          expect(chat.memberPeerIds, isNot(contains('peer-a')));
        }
        if (scenario == 'sender denied') {
          expect(chat.membershipCheck, isNotNull);
          expect(facade.controls.single.peerId, 'owner-peer');
          expect(facade.controls.single.kind, 'groupMembers');
        } else {
          expect(facade.controls, isEmpty);
        }
        expect(facade.groupPushMessageIds, isEmpty);
        expect(facade.pushes, isEmpty);
      },
    );
  }

  test(
    'unconfirmed group media never sends a direct payload or push',
    () async {
      facade.groupSendPayloadReceipt = ChatSendReceipt.empty;
      facade.directSendPayloadReceipt = const ChatSendReceipt(
        sent: true,
        relayServers: <String>['https://relay.test'],
      );
      final handler = ChatGroupOutboundHandler(
        facade: facade,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        ),
        mediaOutboundService: ChatMediaOutboundService(
          facade: facade,
          relayMediaTransfer: const RelayMediaTransferService(),
        ),
      );
      MessageStatus? status;

      await handler.sendFile(
        groupChat(),
        messageId: 'media-fallback',
        fileName: 'photo.jpg',
        fileBytes: Uint8List.fromList(<int>[1, 2, 3]),
        fileSizeBytes: 3,
        mimeType: 'image/jpeg',

        collectGroupRecipients: (_) => const <String>['peer-a', 'peer-b'],
        ensureGroupKey: (_) async => 'key',
        encryptGroupBytes: ({required groupId, required plainBytes}) async =>
            plainBytes,
        encryptGroupText: ({required groupId, required plainText}) async =>
            plainText,
        replySenderLabel: (_, _) => null,
        replyTextPreview: (_) => null,
        replyKind: (_) => null,
        updateFileProgress:
            (
              _,
              _, {
              required sentBytes,
              required totalBytes,
              required statusText,
            }) async {},
        rememberOutgoingRelayMediaState: (_) async {},
        forgetOutgoingRelayMediaState: (_, _) async {},
        replaceMessage: (_, _, transform) async {
          final current = Message(
            id: 'media-fallback',
            peerId: 'group:1',
            text: 'photo.jpg',
            incoming: false,
            timestamp: DateTime.fromMillisecondsSinceEpoch(1),
            kind: MessageKind.file,
            status: MessageStatus.sending,
          );
          status = transform(current).status;
        },
        clearProgressUpdate: (_, _) {},
        saveMediaFile:
            ({
              required peerId,
              required messageId,
              required fileName,
              required sourcePath,
            }) async {
              return sourcePath;
            },
        saveMediaBytes:
            ({
              required peerId,
              required messageId,
              required fileName,
              required bytes,
            }) async {
              return '/tmp/$fileName';
            },
        ensureThumbnail: (_) async => null,
        transferStatusForError: (_, {required fallback}) => fallback,
        setStatus: (_, _, {error}) {},
        notifyMessageUpdated: (_) {},
      );

      expect(status, MessageStatus.failed);
      expect(facade.payloadCount, 1);
      expect(facade.groupPushMessageIds, isEmpty);
      expect(facade.pushes, isEmpty);
    },
  );

  test(
    'owner does not overwrite relay membership before outbound message',
    () async {
      facade.sendPayloadReceipt = const ChatSendReceipt(
        sent: true,
        relayServers: <String>['https://relay.test'],
      );
      final handler = ChatGroupOutboundHandler(
        facade: facade,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        ),
        mediaOutboundService: ChatMediaOutboundService(
          facade: facade,
          relayMediaTransfer: const RelayMediaTransferService(),
        ),
      );

      await handler.sendMessage(
        groupChat(),
        Message(
          id: 'msg-2',
          peerId: 'group:1',
          text: 'hello',
          incoming: false,
          timestamp: DateTime.fromMillisecondsSinceEpoch(1),
          status: MessageStatus.sending,
        ),

        ensureGroupKey: (_) async => 'key',
        encryptGroupBytes: ({required groupId, required plainBytes}) async =>
            plainBytes,
        encryptGroupText: ({required groupId, required plainText}) async =>
            plainText,
        collectGroupRecipients: (_) => const <String>['peer-a', 'peer-b'],
        updateMessageStatusById: (_, _, _) async {},
        setStatus: (_, _, {error}) {},
      );

      expect(facade.groupMemberUpdates, isEmpty);
      expect(facade.groupPushMessageIds, ['msg-2']);
    },
  );

  test(
    'broadcastGroupMembersUpdate wakes recipients with legacy direct push',
    () async {
      await service.broadcastGroupMembersUpdate(
        groupChat: groupChat(),
        recipients: const <String>['peer-a', 'peer-b'],
        action: 'add',
        changedPeerIds: const <String>['peer-b'],
      );

      expect(facade.controls.map((item) => item.kind), [
        'groupMembers',
        'groupMembers',
      ]);
      expect(facade.pushes.map((item) => item.peerId), ['peer-a', 'peer-b']);
      expect(facade.pushes.map((item) => item.data?['type']), [
        'group_members_update',
        'group_members_update',
      ]);
      expect(facade.pushes.map((item) => item.data?['wakeUpOnly']), [
        true,
        true,
      ]);
      expect(
        facade.pushes
            .map(
              (item) => (item.data?['groupMembers'] as Map?)?['senderPeerId'],
            )
            .toList(),
        ['owner-peer', 'owner-peer'],
      );
      expect(facade.directPushNotificationTypes, [isNull, isNull]);
    },
  );

  for (final actor in ['owner-peer', 'admin-peer']) {
    test(
      'serializes add then remove during reliable fanout for $actor',
      () async {
        facade.localPeerId = actor;
        final chat = Chat(
          peerId: 'group:1',
          name: 'PRIVATE_NAME',
          isGroup: true,
          ownerPeerId: 'owner-peer',
          memberPeerIds: ['owner-peer', 'admin-peer'],
          adminPeerIds: ['admin-peer'],
          delegationVersion: 4,
          adminDelegations: {
            'admin-peer': await _validDelegation(
              groupId: 'group:1',
              adminPeerId: 'admin-peer',
              delegationVersion: 4,
            ),
          },
        );
        final chats = {chat.peerId: chat};
        final groups = ChatGroupService(
          facade: facade,
          storage: _FakeStorageService(),
          groupFlowService: service,
        );
        final started = Completer<void>();
        facade.controlMessageGate = Completer<void>();
        facade.onControlMessageSent = (_, _) {
          if (!started.isCompleted) started.complete();
        };
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: (_) {},
          file: lines.add,
          enabled: (_) => true,
        ).context();
        await context.run(() async {
          final add = groups.addGroupParticipants(
            groupId: chat.peerId,
            participantPeerIds: [' new ', 'new'],
            chats: chats,
            persistChatSummary: (_) async {},
            notifyMessageUpdated: (_) {},
          );
          await started.future.timeout(const Duration(seconds: 2));
          final remove = groups.removeGroupParticipants(
            groupId: chat.peerId,
            participantPeerIds: ['new', actor, 'owner-peer'],
            chats: chats,
            persistChatSummary: (_) async {},
            notifyMessageUpdated: (_) {},
          );
          try {
            await Future<void>.delayed(Duration.zero);
            expect(facade.groupMemberUpdates.map((u) => u.memberAction), [
              'add',
            ]);
            expect(chat.memberPeerIds, contains('new'));
          } finally {
            facade.controlMessageGate!.complete();
          }
          await Future.wait([add, remove]);
        });
        expect(facade.groupMemberUpdates.map((u) => u.memberAction), [
          'add',
          'remove',
        ]);
        expect(
          chat.memberPeerIds,
          unorderedEquals(['owner-peer', 'admin-peer']),
        );
        expect(
          facade.controls.where(
            (c) => c.kind == 'groupKey' && c.peerId == 'new',
          ),
          hasLength(1),
        );
        final events = lines
            .where((l) => l.startsWith('{'))
            .map((l) => jsonDecode(l) as Map)
            .where((m) => m['event_code'] == 'GROUP_MEMBERSHIP_CHANGE');
        for (final checkpoint in [
          'group_participant_add',
          'group_participant_remove',
        ]) {
          final stages = events.where((m) => m['checkpoint'] == checkpoint);
          expect(
            stages.map((m) => m['stage']),
            containsAll(['validation', 'persist', 'dispatch']),
          );
          expect(stages.map((m) => m['operation_id']).toSet(), hasLength(1));
        }
        expect(lines.join(), isNot(contains('PRIVATE_NAME')));
      },
    );
  }

  test(
    'a revoked relay token is confirmed by the owner before retry',
    () async {
      facade.localPeerId = 'admin-peer';
      final token = await _validDelegation(
        groupId: 'group:1',
        adminPeerId: facade.peerId,
        delegationVersion: 3,
      );
      final chat = Chat(
        peerId: 'group:1',
        name: 'Group',
        isGroup: true,
        ownerPeerId: 'owner-peer',
        memberPeerIds: ['owner-peer', 'admin-peer'],
        adminPeerIds: ['admin-peer'],
        delegationVersion: 3,
        adminDelegations: {'admin-peer': token},
      );
      facade.groupMemberUpdateError = RelayAdminDelegationRejected(
        RelayWriteReceipt.empty,
      );
      facade.onControlMessageSent = (peer, kind) {
        expect(peer, 'owner-peer');
        expect(kind, 'groupMembers');
        expect(chat.adminDelegations, isEmpty);
        chat.adminDelegations['admin-peer'] = token;
        facade.groupMemberUpdateError = null;
      };
      await service.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
        memberAction: 'add',
        proposedMembers: ['owner-peer', 'admin-peer', 'added'],
        changedPeerIds: ['added'],
      );
      expect(facade.controls, hasLength(1));
      expect(facade.groupMemberUpdates.single.adminDelegation, token);
    },
  );
  test('admin removal uses the current local delegation', () async {
    facade.localPeerId = 'admin-peer';
    final groups = ChatGroupService(
      facade: facade,
      storage: _FakeStorageService(),
      groupFlowService: service,
    );
    final token = await _validDelegation(
      groupId: 'group:1',
      adminPeerId: 'admin-peer',
      delegationVersion: 4,
    );
    final chats = <String, Chat>{
      'group:1': Chat(
        peerId: 'group:1',
        name: 'Group',
        isGroup: true,
        ownerPeerId: 'owner-peer',
        memberPeerIds: const <String>[
          'owner-peer',
          'admin-peer',
          'member-peer',
        ],
        adminPeerIds: const <String>['admin-peer'],
        delegationVersion: 4,
        adminDelegations: <String, Map<String, dynamic>>{'admin-peer': token},
      ),
    };

    await groups.removeGroupParticipants(
      groupId: 'group:1',
      participantPeerIds: const <String>['member-peer'],
      chats: chats,
      persistChatSummary: (_) async {},
      notifyMessageUpdated: (_) {},
    );

    expect(facade.groupMemberUpdates.single.memberAction, 'remove');
    expect(facade.groupMemberUpdates.single.adminDelegation, token);
  });

  test(
    'removal waits for the excluded peer and excludes it from key fanout',
    () async {
      facade.controlMessageGate = Completer<void>();
      final started = Completer<void>();
      facade.onControlMessageSent = (peer, kind) {
        if (!started.isCompleted) started.complete();
      };
      final groups = ChatGroupService(
        facade: facade,
        storage: _FakeStorageService(),
        groupFlowService: service,
      );
      final chats = <String, Chat>{
        'group:1': Chat(
          peerId: 'group:1',
          name: 'Group',
          isGroup: true,
          ownerPeerId: 'owner-peer',
          memberPeerIds: const <String>[
            'owner-peer',
            'remaining',
            'member-peer',
          ],
        ),
      };

      try {
        final removal = groups.removeGroupParticipants(
          groupId: 'group:1',
          participantPeerIds: const <String>['member-peer'],
          chats: chats,
          persistChatSummary: (_) async {},
          notifyMessageUpdated: (_) {},
        );
        await started.future.timeout(const Duration(seconds: 2));
        expect(facade.controls.single, (
          peerId: 'member-peer',
          kind: 'groupMembers',
        ));
        final remainingQueued = Completer<void>();
        facade.onControlMessageSent = (peer, kind) {
          if (peer == 'remaining' && kind == 'groupKey') {
            remainingQueued.complete();
          }
        };
        facade.controlMessageGate!.complete();
        await removal;
        await remainingQueued.future.timeout(const Duration(seconds: 2));
        expect(
          facade.controls
              .where((c) => c.kind == 'groupKey')
              .map((c) => c.peerId),
          ['remaining'],
        );
        expect(chats['group:1']!.memberPeerIds, ['owner-peer', 'remaining']);
        expect(facade.groupMemberUpdates.single.memberAction, 'remove');
      } finally {
        if (!facade.controlMessageGate!.isCompleted) {
          facade.controlMessageGate!.complete();
        }
      }
    },
  );

  test(
    'admin removal without delegation fails before relay mutation',
    () async {
      facade.localPeerId = 'admin-peer';
      final groups = ChatGroupService(
        facade: facade,
        storage: _FakeStorageService(),
        groupFlowService: service,
      );
      final chats = <String, Chat>{
        'group:1': Chat(
          peerId: 'group:1',
          name: 'Group',
          isGroup: true,
          ownerPeerId: 'owner-peer',
          memberPeerIds: const <String>[
            'owner-peer',
            'admin-peer',
            'member-peer',
          ],
          adminPeerIds: const <String>['admin-peer'],
          delegationVersion: 4,
        ),
      };

      await expectLater(
        groups.removeGroupParticipants(
          groupId: 'group:1',
          participantPeerIds: const <String>['member-peer'],
          chats: chats,
          persistChatSummary: (_) async {},
          notifyMessageUpdated: (_) {},
        ),
        throwsStateError,
      );

      expect(facade.groupMemberUpdates, isEmpty);
      expect(chats['group:1']!.memberPeerIds, contains('member-peer'));
    },
  );

  test('missing delegation recovery request is rate limited', () async {
    facade.localPeerId = 'admin-peer';
    service = ChatGroupFlowService(
      facade: facade,
      groupKeyService: groupKeys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => facade.peerId,
      ),
      nextLocalMessageId: () => 'm1',
      delegationRequestCooldown: const Duration(seconds: 10),
      delegationRecoveryTimeout: const Duration(milliseconds: 20),
    );
    final chat = Chat(
      peerId: 'group:1',
      name: 'Group',
      isGroup: true,
      ownerPeerId: 'owner-peer',
      memberPeerIds: const <String>['owner-peer', 'admin-peer', 'member-peer'],
      adminPeerIds: const <String>['admin-peer'],
      delegationVersion: 4,
    );

    for (var i = 0; i < 2; i += 1) {
      await expectLater(
        service.syncGroupMembershipWithRelay(
          chat,
          requireSuccess: true,
          memberAction: 'remove',
          changedPeerIds: const <String>['member-peer'],
        ),
        throwsStateError,
      );
    }

    expect(
      facade.controls.where(
        (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
      ),
      hasLength(1),
    );
    expect(facade.groupMemberUpdates, isEmpty);
  });

  test('missing delegation may be requested again after cooldown', () async {
    facade.localPeerId = 'admin-peer';
    service = ChatGroupFlowService(
      facade: facade,
      groupKeyService: groupKeys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => facade.peerId,
      ),
      nextLocalMessageId: () => 'm1',
      delegationRequestCooldown: const Duration(milliseconds: 10),
      delegationRecoveryTimeout: const Duration(milliseconds: 5),
    );
    final chat = Chat(
      peerId: 'group:1',
      name: 'Group',
      isGroup: true,
      ownerPeerId: 'owner-peer',
      memberPeerIds: const <String>['owner-peer', 'admin-peer', 'member-peer'],
      adminPeerIds: const <String>['admin-peer'],
      delegationVersion: 4,
    );

    await expectLater(
      service.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
        memberAction: 'remove',
        changedPeerIds: const <String>['member-peer'],
      ),
      throwsStateError,
    );
    await Future<void>.delayed(const Duration(milliseconds: 15));
    await expectLater(
      service.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
        memberAction: 'remove',
        changedPeerIds: const <String>['member-peer'],
      ),
      throwsStateError,
    );

    expect(
      facade.controls.where(
        (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
      ),
      hasLength(2),
    );
    expect(facade.groupMemberUpdates, isEmpty);
  });

  test('delegation recovery performs at most one relay mutation', () async {
    facade.localPeerId = 'admin-peer';
    final chat = Chat(
      peerId: 'group:1',
      name: 'Group',
      isGroup: true,
      ownerPeerId: 'owner-peer',
      memberPeerIds: const <String>['owner-peer', 'admin-peer', 'member-peer'],
      adminPeerIds: const <String>['admin-peer'],
      delegationVersion: 4,
    );
    final token = await _validDelegation(
      groupId: 'group:1',
      adminPeerId: 'admin-peer',
      delegationVersion: 4,
    );
    facade.onControlMessageSent = (peerId, kind) {
      if (peerId == 'owner-peer' && kind == 'groupMembers') {
        chat.adminDelegations['admin-peer'] = token;
      }
    };
    service = ChatGroupFlowService(
      facade: facade,
      groupKeyService: groupKeys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => facade.peerId,
      ),
      nextLocalMessageId: () => 'm1',
      delegationRecoveryTimeout: const Duration(milliseconds: 50),
    );

    await service.syncGroupMembershipWithRelay(
      chat,
      requireSuccess: true,
      memberAction: 'remove',
      changedPeerIds: const <String>['member-peer'],
    );

    expect(
      facade.controls.where(
        (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
      ),
      hasLength(1),
    );
    expect(facade.groupMemberUpdates, hasLength(1));
    expect(facade.groupMemberUpdates.single.adminDelegation, same(token));
  });

  test('expired delegation requests a fresh token from owner', () async {
    facade.localPeerId = 'admin-peer';
    service = ChatGroupFlowService(
      facade: facade,
      groupKeyService: groupKeys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => facade.peerId,
      ),
      nextLocalMessageId: () => 'm1',
      delegationRecoveryTimeout: const Duration(milliseconds: 20),
    );
    final expiredToken = <String, dynamic>{
      'version': 1,
      'groupId': 'group:1',
      'adminPeerId': 'admin-peer',
      'delegationVersion': 4,
      'expiresAtMs': DateTime.now().millisecondsSinceEpoch - 1000,
      'ownerSig': 'expired-owner-signature',
    };
    final chat = Chat(
      peerId: 'group:1',
      name: 'Group',
      isGroup: true,
      ownerPeerId: 'owner-peer',
      memberPeerIds: const <String>['owner-peer', 'admin-peer', 'member-peer'],
      adminPeerIds: const <String>['admin-peer'],
      delegationVersion: 4,
      adminDelegations: <String, Map<String, dynamic>>{
        'admin-peer': expiredToken,
      },
    );

    await expectLater(
      service.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
        memberAction: 'remove',
        changedPeerIds: const <String>['member-peer'],
      ),
      throwsStateError,
    );

    expect(
      facade.controls.where(
        (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
      ),
      hasLength(1),
    );
    expect(facade.groupMemberUpdates, isEmpty);
  });

  test(
    'expired delegation never reaches relay before fresh owner response',
    () async {
      facade.localPeerId = 'admin-peer';
      final expiredToken = <String, dynamic>{
        'version': 1,
        'groupId': 'group:1',
        'adminPeerId': 'admin-peer',
        'delegationVersion': 4,
        'expiresAtMs': DateTime.now().millisecondsSinceEpoch - 1000,
        'ownerSig': 'expired-owner-signature',
      };
      final freshToken = await _validDelegation(
        groupId: 'group:1',
        adminPeerId: 'admin-peer',
        delegationVersion: 4,
      );
      final chat = Chat(
        peerId: 'group:1',
        name: 'Group',
        isGroup: true,
        ownerPeerId: 'owner-peer',
        memberPeerIds: const <String>[
          'owner-peer',
          'admin-peer',
          'member-peer',
        ],
        adminPeerIds: const <String>['admin-peer'],
        delegationVersion: 4,
        adminDelegations: <String, Map<String, dynamic>>{
          'admin-peer': expiredToken,
        },
      );
      facade.onControlMessageSent = (peerId, kind) {
        if (peerId == 'owner-peer' && kind == 'groupMembers') {
          expect(facade.groupMemberUpdates, isEmpty);
          chat.adminDelegations['admin-peer'] = freshToken;
        }
      };
      service = ChatGroupFlowService(
        facade: facade,
        groupKeyService: groupKeys,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        ),
        nextLocalMessageId: () => 'm1',
        delegationRecoveryTimeout: const Duration(milliseconds: 50),
      );

      await service.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
        memberAction: 'remove',
        changedPeerIds: const <String>['member-peer'],
      );

      expect(facade.groupMemberUpdates, hasLength(1));
      expect(
        facade.groupMemberUpdates.single.adminDelegation,
        same(freshToken),
      );
      expect(
        facade.groupMemberUpdates.any(
          (update) =>
              identical(update.adminDelegation, expiredToken) ||
              update.adminDelegation?['ownerSig'] == 'expired-owner-signature',
        ),
        isFalse,
      );
    },
  );

  test('expired delegation accepts only a usable fresh owner token', () async {
    facade.localPeerId = 'admin-peer';
    final expiredToken = <String, dynamic>{
      'version': 1,
      'groupId': 'group:1',
      'adminPeerId': 'admin-peer',
      'delegationVersion': 4,
      'expiresAtMs': DateTime.now().millisecondsSinceEpoch - 1000,
      'ownerSig': 'expired-owner-signature',
    };
    final stillExpiredResponse = <String, dynamic>{
      'version': 1,
      'groupId': 'group:1',
      'adminPeerId': 'admin-peer',
      'delegationVersion': 4,
      'expiresAtMs': DateTime.now().millisecondsSinceEpoch - 1,
      'ownerSig': 'stale-owner-response',
    };
    final chat = Chat(
      peerId: 'group:1',
      name: 'Group',
      isGroup: true,
      ownerPeerId: 'owner-peer',
      memberPeerIds: const <String>['owner-peer', 'admin-peer', 'member-peer'],
      adminPeerIds: const <String>['admin-peer'],
      delegationVersion: 4,
      adminDelegations: <String, Map<String, dynamic>>{
        'admin-peer': expiredToken,
      },
    );
    facade.onControlMessageSent = (peerId, kind) {
      if (peerId == 'owner-peer' && kind == 'groupMembers') {
        chat.adminDelegations['admin-peer'] = stillExpiredResponse;
      }
    };
    service = ChatGroupFlowService(
      facade: facade,
      groupKeyService: groupKeys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => facade.peerId,
      ),
      nextLocalMessageId: () => 'm1',
      delegationRecoveryTimeout: const Duration(milliseconds: 20),
    );

    await expectLater(
      service.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
        memberAction: 'remove',
        changedPeerIds: const <String>['member-peer'],
      ),
      throwsStateError,
    );

    expect(facade.groupMemberUpdates, isEmpty);
  });

  test(
    'delegation recovery timeout fails once and a later user call may retry after cooldown',
    () async {
      facade.localPeerId = 'admin-peer';
      service = ChatGroupFlowService(
        facade: facade,
        groupKeyService: groupKeys,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => facade.peerId,
        ),
        nextLocalMessageId: () => 'm1',
        delegationRequestCooldown: const Duration(milliseconds: 30),
        delegationRecoveryTimeout: const Duration(milliseconds: 5),
      );
      final chat = Chat(
        peerId: 'group:1',
        name: 'Group',
        isGroup: true,
        ownerPeerId: 'owner-peer',
        memberPeerIds: const <String>[
          'owner-peer',
          'admin-peer',
          'member-peer',
        ],
        adminPeerIds: const <String>['admin-peer'],
        delegationVersion: 4,
      );

      var firstErrors = 0;
      try {
        await service.syncGroupMembershipWithRelay(
          chat,
          requireSuccess: true,
          memberAction: 'remove',
          changedPeerIds: const <String>['member-peer'],
        );
        fail('Expected missing delegation after recovery timeout');
      } on StateError {
        firstErrors += 1;
      }

      expect(firstErrors, 1);
      expect(facade.groupMemberUpdates, isEmpty);
      expect(
        facade.controls.where(
          (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
        ),
        hasLength(1),
      );

      await expectLater(
        service.syncGroupMembershipWithRelay(
          chat,
          requireSuccess: true,
          memberAction: 'remove',
          changedPeerIds: const <String>['member-peer'],
        ),
        throwsStateError,
      );
      expect(facade.groupMemberUpdates, isEmpty);
      expect(
        facade.controls.where(
          (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
        ),
        hasLength(1),
      );

      await Future<void>.delayed(const Duration(milliseconds: 35));

      await expectLater(
        service.syncGroupMembershipWithRelay(
          chat,
          requireSuccess: true,
          memberAction: 'remove',
          changedPeerIds: const <String>['member-peer'],
        ),
        throwsStateError,
      );

      expect(facade.groupMemberUpdates, isEmpty);
      expect(
        facade.controls.where(
          (item) => item.peerId == 'owner-peer' && item.kind == 'groupMembers',
        ),
        hasLength(2),
      );
    },
  );

  test('failed group creation removes staged chat and group key', () async {
    facade.groupMemberUpdateError = StateError('relay unavailable');
    final groups = ChatGroupService(
      facade: facade,
      storage: _FakeStorageService(),
      groupFlowService: service,
    );
    final chats = <String, Chat>{};
    var persisted = false;

    await expectLater(
      groups.createGroupChat(
        name: 'Group',
        memberPeerIds: const <String>['peer-a'],
        chats: chats,
        persistChatSummary: (_) async => persisted = true,
        notifyMessageUpdated: (_) {},
      ),
      throwsStateError,
    );

    expect(chats, isEmpty);
    expect(persisted, isFalse);
    expect(groupKeyStore.data, isEmpty);
  });

  test('message receipt payload is classified', () {
    final codec = ChatOutboundCodec(localPeerIdProvider: () => 'peer-b');
    final classifier = ChatInboundClassifier(
      decodeGroupInvitePayload: codec.decodeGroupInvitePayload,
      decodeGroupKeyPayload: codec.decodeGroupKeyPayload,
      decodeGroupDeletePayload: codec.decodeGroupDeletePayload,
      decodeGroupChatDeletePayload: codec.decodeGroupChatDeletePayload,
      decodeGroupMembersPayload: codec.decodeGroupMembersPayload,
      decodeGroupMessagePayload: codec.decodeGroupMessagePayload,
      decodeGroupSecurePayloadRaw: codec.decodeGroupSecurePayloadRaw,
      decodeGroupKeyRequestPayload: codec.decodeGroupKeyRequestPayload,
      decodeDirectBlobRefPayload: codec.decodeDirectBlobRefPayload,
      decodeGroupBlobRefPayload: codec.decodeGroupBlobRefPayload,
      decodeMessageReceiptPayload: codec.decodeMessageReceiptPayload,
      decodeAccountPairRequestPayload: (_) => null,
      decodeAccountPairApprovalPayload: (_) => null,
      decodeAccountPairRejectionPayload: (_) => null,
      decodeAccountMembershipUpdatePayload: (_) => null,
    );

    final payload = codec.encodeMessageReceiptPayload(
      chatId: 'group:1',
      isGroup: true,
      messageIds: const <String>['m1'],
      status: MessageReceiptStatus.read.name,
      atMs: 42,
    );

    final dispatch = classifier.classifyIncomingMessage(
      ChatMessage(id: 'r1', peerId: 'peer-a', text: payload, kind: 'receipt'),
    );

    expect(dispatch, isA<IncomingMessageReceiptDispatch>());
    dispatch as IncomingMessageReceiptDispatch;
    expect(dispatch.payload.chatId, 'group:1');
    expect(dispatch.payload.isGroup, isTrue);
    expect(dispatch.payload.messageIds, ['m1']);
    expect(dispatch.payload.status, MessageReceiptStatus.read.name);
    expect(dispatch.payload.senderPeerId, 'peer-b');
  });
}
