import 'dart:typed_data';
import 'dart:convert';
import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_group_inbound_coordinator.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_inbound_classifier.dart';
import 'package:peerlink/features/chat/application/chat_inbound_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';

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

class _FakeRuntime extends Fake implements ChatRuntimeApi {
  _FakeRuntime(this.localPeerId);

  final String localPeerId;
  final List<({String peerId, String kind})> controls = [];
  final List<String> wakeUps = [];
  final List<String> controlTexts = [];

  @override
  String get peerId => localPeerId;

  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    controls.add((peerId: peerId, kind: kind));
    controlTexts.add(text);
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
    wakeUps.add(directPeerId);
  }
}

class _FakeInboundService extends Fake implements ChatInboundService {
  @override
  Future<void> handleIncomingGroupKey(
    ChatMessage msg, {
    required IncomingGroupKeyPayload? payload,
    required IncomingGroupKeyPayload? Function(String) normalizePayload,
    required bool Function(String) isGroupDeleted,
    required Future<void> Function({
      required String groupId,
      required String groupKeyBase64,
      required int keyVersion,
    })
    applyIncomingGroupKey,
  }) => applyIncomingGroupKey(
    groupId: payload!.groupId,
    groupKeyBase64: payload.groupKey,
    keyVersion: payload.keyVersion,
  );
}

class _HistoricalStore extends _MemoryGroupKeyStore
    implements HistoricalGroupKeyStore {
  ({String keyBase64, int version})? current;
  final retained = <int, String>{};
  @override
  Future<({String keyBase64, int version})?> readCurrent(
    String groupId,
  ) async => current;
  @override
  Future<String?> readVersion(String groupId, int version) async =>
      current?.version == version ? current?.keyBase64 : retained[version];
  @override
  Future<List<String>> readCandidates(String groupId) async =>
      current == null ? [] : [current!.keyBase64];
}

class _FakeInboundClassifier extends Fake implements ChatInboundClassifier {}

class _FakeSummaryService extends Fake implements ChatSummaryService {}

ChatGroupInboundCoordinator _coordinator({
  required _FakeRuntime runtime,
  required ChatGroupFlowService groupFlowService,
  required GroupKeyService groupKeyService,
  required Map<String, Chat> chats,
}) {
  return ChatGroupInboundCoordinator(
    showMessageNotification:
        ({
          required fromPeerId,
          required message,
          required badgeCount,
          chatId,
          messageId,
          senderPeerId,
          groupTitle,
        }) async {},
    facade: runtime,
    inboundService: _FakeInboundService(),
    inboundClassifier: _FakeInboundClassifier(),
    chatSummaryService: _FakeSummaryService(),
    groupFlowService: groupFlowService,
    groupKeyService: groupKeyService,
    outboundCodec: ChatOutboundCodec(localPeerIdProvider: () => runtime.peerId),
    chats: chats,
    isGroupDeleted: (_) => false,
    restoreDeletedGroup: (_) async {},
    persistChatSummary: (_) async {},
    appendMessage: (_, _) async {},
    removeMessageByAuthorWithMediaCleanup: (_, _, _) async => false,
    notifyMessageUpdated: (_) {},
    notifyNewMessage: (_) {},
    unreadMessagesCount: () => 0,
    decryptGroupText: (_) async => null,
    decryptGroupBytes: ({required groupId, required encryptedBytes}) async =>
        null,
    decodeGroupBlobBytes: ({required groupId, required encryptedBytes}) async =>
        Uint8List(0),
    saveGroupAvatarBytes:
        ({
          required groupChat,
          required bytes,
          required mimeType,
          required updatedAtMs,
        }) async {},
    rotateGroupKey: (_, {required recipients}) async {},
    syncGroupMembershipWithRelay: (_) async {},
    broadcastGroupMembersUpdate:
        ({
          required groupChat,
          required recipients,
          required action,
          required changedPeerIds,
          avatarBlobId,
          avatarMimeType,
          avatarFileSizeBytes,
          avatarUpdatedAtMs,
        }) async {},
    deleteChatLocal:
        (_, {rememberDeletedGroup = false, deletedByPeerId}) async {},
    restoreGroupBlobText:
        ({required groupId, required blobId, relayServers, fallback}) async =>
            null,
    restoreMediaInBackground: (_, {required isGroup, force = false}) {},
  );
}

IncomingGroupKeyRequestPayload _request({
  String requesterPeerId = 'member-peer',
  String ownerPeerId = 'owner-peer',
  int? currentKeyVersion,
  String? failedSenderPeerId,
}) => IncomingGroupKeyRequestPayload(
  groupId: 'group:1',
  ownerPeerId: ownerPeerId,
  requesterPeerId: requesterPeerId,
  failedMessageId: 'failed-message',
  currentKeyVersion: currentKeyVersion,
  failedSenderPeerId: failedSenderPeerId,
  raw: const <String, dynamic>{},
);

void main() {
  late _FakeRuntime runtime;
  late GroupKeyService groupKeyService;
  late ChatGroupFlowService groupFlowService;
  late Map<String, Chat> chats;

  setUp(() async {
    runtime = _FakeRuntime('admin-peer');
    groupKeyService = GroupKeyService(_MemoryGroupKeyStore());
    await groupKeyService.ensureGroupKey('group:1');
    groupFlowService = ChatGroupFlowService(
      facade: runtime,
      groupKeyService: groupKeyService,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => runtime.peerId,
      ),
      nextLocalMessageId: () => 'local',
    );
    chats = <String, Chat>{
      'group:1': Chat(
        peerId: 'group:1',
        name: 'Group',
        isGroup: true,
        ownerPeerId: 'owner-peer',
        adminPeerIds: <String>['admin-peer'],
        memberPeerIds: <String>['owner-peer', 'admin-peer', 'member-peer'],
      ),
    };
  });

  test('known member administrator resends the current key', () async {
    final coordinator = _coordinator(
      runtime: runtime,
      groupFlowService: groupFlowService,
      groupKeyService: groupKeyService,
      chats: chats,
    );

    await coordinator.handleKeyRequest(
      ChatMessage(
        id: 'request-1',
        peerId: 'member-peer',
        senderPeerId: 'member-peer',
        text: 'ignored',
      ),
      payload: _request(),
    );

    expect(runtime.controls, [(peerId: 'member-peer', kind: 'groupKey')]);
    expect(runtime.wakeUps, ['member-peer']);
  });

  test(
    'owner syncs the stale sender as well as the reporting member',
    () async {
      final owner = _FakeRuntime('owner-peer');
      final codec = ChatOutboundCodec(localPeerIdProvider: () => owner.peerId);
      final flow = ChatGroupFlowService(
        facade: owner,
        groupKeyService: groupKeyService,
        outboundCodec: codec,
        nextLocalMessageId: () => 'local',
      );
      final coordinator = _coordinator(
        runtime: owner,
        groupFlowService: flow,
        groupKeyService: groupKeyService,
        chats: chats,
      );
      final stale = GroupKeyService(_MemoryGroupKeyStore());
      await stale.ensureGroupKey('group:1');
      final current = await groupKeyService.rotateGroupKey('group:1');
      GroupMessageCryptoService crypto(GroupKeyService keys) =>
          GroupMessageCryptoService(
            groupKeyService: keys,
            securePayloadPrefix: 'secure:',
          );
      Future<String?> sendAndRead() async =>
          crypto(groupKeyService).decryptGroupText(
            (await crypto(
              stale,
            ).encryptGroupText(groupId: 'group:1', plainText: 'fixture'))!,
          );
      expect(await sendAndRead(), isNull);
      final msg = ChatMessage(
        id: 'request',
        peerId: 'admin-peer',
        text: 'ignored',
      );
      await coordinator.handleKeyRequest(
        msg,
        payload: _request(
          requesterPeerId: 'admin-peer',
          failedSenderPeerId: 'member-peer',
        ),
      );
      expect(owner.controls.map((c) => c.peerId), [
        'admin-peer',
        'member-peer',
      ]);
      final response =
          jsonDecode(
                owner.controlTexts.last.substring(
                  ChatOutboundCodec.groupKeyPrefix.length,
                ),
              )
              as Map;
      await stale.applyIncomingGroupKey(
        groupId: 'group:1',
        groupKeyBase64: response['groupKey'] as String,
        keyVersion: response['keyVersion'] as int,
      );
      expect(await sendAndRead(), 'fixture');
      expect(groupKeyService.keyVersionForGroup('group:1'), current.version);
      owner.controls.clear();
      await coordinator.handleKeyRequest(
        msg,
        payload: _request(
          requesterPeerId: 'admin-peer',
          failedSenderPeerId: 'removed-peer',
        ),
      );
      expect(owner.controls.map((c) => c.peerId), ['admin-peer']);
    },
  );

  test(
    'member reads independent key arrival and never mints after removal',
    () async {
      final store = _HistoricalStore();
      final keys = GroupKeyService(store);
      final flow = ChatGroupFlowService(
        facade: runtime,
        groupKeyService: keys,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => runtime.peerId,
        ),
        nextLocalMessageId: () => 'local',
      );
      final key = base64Encode(List.filled(32, 9));
      store.current = (keyBase64: key, version: 3);
      expect(await flow.ensureGroupKey(chats['group:1']!), key);
      store.current = null;
      await expectLater(
        flow.ensureGroupKey(chats['group:1']!),
        throwsA(isA<GroupKeyUnavailableException>()),
      );
      expect(store.data, isEmpty);
    },
  );

  test('request reports durable version rather than stale cache', () async {
    final store = _HistoricalStore()
      ..current = (keyBase64: base64Encode(List.filled(32, 1)), version: 1);
    final keys = GroupKeyService(store);
    await keys.loadCurrentKey('group:1');
    store.current = (keyBase64: base64Encode(List.filled(32, 12)), version: 12);
    final flow = ChatGroupFlowService(
      facade: runtime,
      groupKeyService: keys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => runtime.peerId,
      ),
      nextLocalMessageId: () => 'local',
    );
    await flow.requestCurrentGroupKey(
      chats['group:1']!,
      failedMessageId: 'fixture',
    );
    final payload =
        jsonDecode(
              runtime.controlTexts.single.substring(
                ChatOutboundCodec.groupKeyRequestPrefix.length,
              ),
            )
            as Map;
    expect(payload['currentKeyVersion'], 12);
    expect(
      payload['currentKeyFingerprint'],
      sha256.convert(List.filled(32, 12)).toString(),
    );
  });

  test(
    'superseded conflicting control can finish without overwriting history',
    () async {
      final oldKey = base64Encode(List.filled(32, 1));
      final newKey = base64Encode(List.filled(32, 2));
      final store = _HistoricalStore()
        ..retained[1] = oldKey
        ..current = (keyBase64: newKey, version: 2);
      final keys = GroupKeyService(store);
      final coordinator = _coordinator(
        runtime: runtime,
        groupFlowService: groupFlowService,
        groupKeyService: keys,
        chats: chats,
      );
      await coordinator.handleKey(
        ChatMessage(
          id: 'old',
          peerId: 'owner-peer',
          senderPeerId: 'owner-peer',
          text: '',
        ),
        payload: IncomingGroupKeyPayload(
          groupId: 'group:1',
          groupKey: base64Encode(List.filled(32, 3)),
          keyVersion: 1,
          raw: {'ownerPeerId': 'owner-peer'},
        ),
      );
      expect(await keys.loadKey('group:1', 1), oldKey);
      expect(await keys.loadCurrentKey('group:1'), newKey);
      expect(runtime.controls, isEmpty);
    },
  );

  for (final owner in [false, true]) {
    test(
      'authenticated current key collision initiates recovery owner=$owner',
      () async {
        if (owner) runtime = _FakeRuntime('owner-peer');
        final flow = ChatGroupFlowService(
          facade: runtime,
          groupKeyService: groupKeyService,
          outboundCodec: ChatOutboundCodec(
            localPeerIdProvider: () => runtime.peerId,
          ),
          nextLocalMessageId: () => 'local',
        );
        final coordinator = _coordinator(
          runtime: runtime,
          groupFlowService: flow,
          groupKeyService: groupKeyService,
          chats: chats,
        );
        final sender = owner ? 'admin-peer' : 'owner-peer';
        final old = groupKeyService.keyForGroup('group:1');
        final different = base64Encode(List.filled(32, 7));
        await coordinator.handleKey(
          ChatMessage(
            id: 'control',
            peerId: sender,
            senderPeerId: sender,
            text: '',
          ),
          payload: IncomingGroupKeyPayload(
            groupId: 'group:1',
            groupKey: different,
            keyVersion: 1,
            raw: {'ownerPeerId': 'owner-peer'},
          ),
        );
        expect(groupKeyService.keyForGroup('group:1'), isNot(different));
        if (owner) {
          expect(groupKeyService.keyVersionForGroup('group:1'), 2);
          expect(runtime.controls.map((c) => c.kind), everyElement('groupKey'));
          expect(runtime.controls, hasLength(2));
        } else {
          expect(groupKeyService.keyForGroup('group:1'), old);
          expect(runtime.controls.single, (
            peerId: 'owner-peer',
            kind: 'groupKeyRequest',
          ));
        }
      },
    );
  }

  for (final trusted in [true, false]) {
    test(
      'only validated requester triggers automatic redistribution trusted=$trusted',
      () async {
        runtime = _FakeRuntime('owner-peer');
        groupFlowService = ChatGroupFlowService(
          facade: runtime,
          groupKeyService: groupKeyService,
          outboundCodec: ChatOutboundCodec(
            localPeerIdProvider: () => runtime.peerId,
          ),
          nextLocalMessageId: () => 'local',
        );
        final coordinator = _coordinator(
          runtime: runtime,
          groupFlowService: groupFlowService,
          groupKeyService: groupKeyService,
          chats: chats,
        );
        final old = groupKeyService.keyForGroup('group:1');
        await coordinator.handleKeyRequest(
          ChatMessage(
            id: 'request',
            peerId: trusted ? 'member-peer' : 'stranger',
            senderPeerId: trusted ? 'member-peer' : 'stranger',
            text: 'ignored',
          ),
          payload: _request(currentKeyVersion: 12),
        );
        if (trusted) {
          expect(groupKeyService.keyVersionForGroup('group:1'), 13);
          expect(groupKeyService.keyForGroup('group:1'), isNot(old));
          expect(runtime.controls, hasLength(2));
        } else {
          expect(runtime.controls, isEmpty);
          expect(groupKeyService.keyForGroup('group:1'), old);
        }
      },
    );
  }

  for (final removed in [false, true]) {
    test(
      'recovery refreshes durable current after another runtime changed it removed=$removed',
      () async {
        final old = base64Encode(List.filled(32, 1));
        final updated = base64Encode(List.filled(32, 2));
        final store = _HistoricalStore()
          ..current = (keyBase64: old, version: 1);
        final keys = GroupKeyService(store);
        await keys.loadCurrentKey('group:1');
        // Another runtime commits a rotation or forgets current authority.
        store.current = removed ? null : (keyBase64: updated, version: 2);
        final flow = ChatGroupFlowService(
          facade: runtime,
          groupKeyService: keys,
          outboundCodec: ChatOutboundCodec(
            localPeerIdProvider: () => runtime.peerId,
          ),
          nextLocalMessageId: () => 'local',
        );
        final coordinator = _coordinator(
          runtime: runtime,
          groupFlowService: flow,
          groupKeyService: keys,
          chats: chats,
        );
        await coordinator.handleKeyRequest(
          ChatMessage(
            id: 'request',
            peerId: 'member-peer',
            senderPeerId: 'member-peer',
            text: 'ignored',
          ),
          payload: _request(),
        );
        if (removed) {
          expect(runtime.controls, isEmpty);
          expect(runtime.wakeUps, isEmpty);
          expect(store.data, isEmpty); // No replacement key is minted.
        } else {
          final text = runtime.controlTexts.single;
          final payload = jsonDecode(text.substring(text.indexOf('{'))) as Map;
          expect(payload['groupKey'], updated);
          expect(payload['keyVersion'], 2);
          expect(runtime.wakeUps, ['member-peer']);
        }
      },
    );
  }

  test('requester identity mismatch cannot obtain a group key', () async {
    final coordinator = _coordinator(
      runtime: runtime,
      groupFlowService: groupFlowService,
      groupKeyService: groupKeyService,
      chats: chats,
    );

    await coordinator.handleKeyRequest(
      ChatMessage(
        id: 'request-1',
        peerId: 'attacker-peer',
        senderPeerId: 'attacker-peer',
        text: 'ignored',
      ),
      payload: _request(),
    );

    expect(runtime.controls, isEmpty);
    expect(runtime.wakeUps, isEmpty);
  });

  for (final reason in [
    'group_key_sender_not_member',
    'group_key_sender_not_moderator',
    'group_key_owner_missing',
    'group_key_owner_mismatch',
  ]) {
    test('key-control authority rejects with finite $reason', () async {
      final group = chats['group:1']!;
      var source = 'owner-peer';
      if (reason == 'group_key_sender_not_member') source = 'outsider';
      if (reason == 'group_key_sender_not_moderator') source = 'member-peer';
      if (reason == 'group_key_owner_missing') {
        group.ownerPeerId = '';
        source = 'admin-peer';
      }
      final coordinator = _coordinator(
        runtime: runtime,
        groupFlowService: groupFlowService,
        groupKeyService: groupKeyService,
        chats: chats,
      );
      final before = groupKeyService.keyForGroup('group:1');
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
      ).context();
      await context.run(
        () => coordinator.handleKey(
          ChatMessage(
            id: 'PRIVATE_MESSAGE',
            peerId: source,
            senderPeerId: source,
            text: 'PRIVATE_PAYLOAD',
          ),
          payload: IncomingGroupKeyPayload(
            groupId: 'group:1',
            groupKey: before!,
            keyVersion: 1,
            raw: {
              'ownerPeerId': reason == 'group_key_owner_mismatch'
                  ? 'PRIVATE_OWNER'
                  : 'owner-peer',
            },
          ),
        ),
      );
      final events = lines
          .where((line) => line.startsWith('{'))
          .map((line) => jsonDecode(line) as Map)
          .toList();
      expect(events.single['reason_code'], reason);
      expect(events.single['checkpoint'], 'group_key_control');
      expect(events.single['operation_id'], context.operationId);
      expect(groupKeyService.keyForGroup('group:1'), before);
      expect(lines.join(), isNot(contains('PRIVATE')));
      expect(lines.join(), isNot(contains(before)));
    });
  }

  test('non-administrator cannot answer a group key request', () async {
    runtime = _FakeRuntime('member-peer');
    groupFlowService = ChatGroupFlowService(
      facade: runtime,
      groupKeyService: groupKeyService,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => runtime.peerId,
      ),
      nextLocalMessageId: () => 'local',
    );
    final coordinator = _coordinator(
      runtime: runtime,
      groupFlowService: groupFlowService,
      groupKeyService: groupKeyService,
      chats: chats,
    );

    await coordinator.handleKeyRequest(
      ChatMessage(
        id: 'request-1',
        peerId: 'owner-peer',
        senderPeerId: 'owner-peer',
        text: 'ignored',
      ),
      payload: _request(requesterPeerId: 'owner-peer'),
    );

    expect(runtime.controls, isEmpty);
    expect(runtime.wakeUps, isEmpty);
  });
}
