import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/domain/chat.dart';

class _Store implements GroupKeyStore {
  final data = <String, dynamic>{};
  @override
  Iterable<String> get keys => data.keys;
  @override
  dynamic get(String key) => data[key];
  @override
  Future<void> put(String key, dynamic value) async => data[key] = value;
  @override
  Future<void> putAll(Map<String, dynamic> values) async => data.addAll(values);
  @override
  Future<void> delete(String key) async => data.remove(key);
}

class _Runtime extends Fake implements GroupFlowRuntimePort {
  String local = 'PRIVATE_OWNER';
  int? failAt;
  Completer<void>? gate;
  final controls = <Map<String, dynamic>>[];
  final targets = <String>[];
  @override
  String get peerId => local;
  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    if (gate != null) await gate!.future;
    if (controls.length == failAt) {
      throw TimeoutException('PRIVATE_TRANSPORT');
    }
    expect(kind, 'groupKey');
    targets.add(peerId);
    controls.add(
      jsonDecode(text.substring(ChatOutboundCodec.groupKeyPrefix.length))
          as Map<String, dynamic>,
    );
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
    expect(notificationType, isNull);
    expect(data?['wakeUpOnly'], true);
  }
}

void main() {
  late _Store store;
  late GroupKeyService keys;
  late _Runtime runtime;
  late Chat chat;
  late ChatGroupFlowService flow;
  late DateTime now;
  late List<String> logs;
  late DiagnosticContext context;
  setUp(() async {
    store = _Store();
    keys = GroupKeyService(store);
    await keys.applyIncomingGroupKey(
      groupId: 'PRIVATE_GROUP',
      groupKeyBase64: base64Encode(List.filled(32, 4)),
      keyVersion: 4,
    );
    runtime = _Runtime();
    now = DateTime.utc(2026, 11, 4);
    logs = [];
    context = DiagnosticLogger(
      console: (_) => throw StateError('PRIVATE_SINK'),
      file: logs.add,
      enabled: (_) => true,
    ).context();
    chat = Chat(
      peerId: 'PRIVATE_GROUP',
      name: 'PRIVATE_NAME',
      isGroup: true,
      ownerPeerId: runtime.peerId,
      memberPeerIds: [runtime.peerId, 'PRIVATE_MEMBER', 'PRIVATE_OTHER'],
    );
    flow = ChatGroupFlowService(
      facade: runtime,
      groupKeyService: keys,
      outboundCodec: ChatOutboundCodec(
        localPeerIdProvider: () => runtime.peerId,
      ),
      nextLocalMessageId: () => 'PRIVATE_LOCAL',
      now: () => now,
      diagnostic: context,
    );
  });
  Future<bool> recover({
    int version = 12,
    String requester = 'PRIVATE_MEMBER',
    String? fingerprint,
    Chat? Function()? resolveChat,
  }) => flow.recoverGroupKeyForMember(
    chat,
    requesterPeerId: requester,
    reportedVersion: version,
    reportedFingerprint: fingerprint,
    resolveChat: resolveChat ?? () => chat,
  );

  Matcher repairFailure(DiagnosticReason reason) => throwsA(
    isA<GroupKeyRepairException>().having(
      (e) => e.diagnosticReason,
      'reason',
      reason,
    ),
  );

  test(
    'validated report rotates once and distributes to all other members',
    () async {
      final old = keys.keyForGroup(chat.peerId);
      expect(await recover(), true);
      expect(await recover(), false);
      expect(keys.keyVersionForGroup(chat.peerId), 13);
      expect(keys.keyForGroup(chat.peerId), isNot(old));
      expect(runtime.targets, ['PRIVATE_MEMBER', 'PRIVATE_OTHER']);
      expect(runtime.controls.map((c) => c['keyVersion']), everyElement(13));
      expect(logs.join(), isNot(contains('PRIVATE')));
      expect(logs.join(), isNot(contains(keys.keyForGroup(chat.peerId)!)));
      final events = logs.map((line) => jsonDecode(line) as Map).toList();
      expect(
        events.any(
          (e) =>
              e['result'] == 'success' && e['checkpoint'] == 'group_key_repair',
        ),
        true,
      );
      expect(
        events.every((e) => e['operation_id'] == context.operationId),
        true,
      );
    },
  );

  test(
    'same version with matching fingerprint or legacy request does not rotate',
    () async {
      final before = Map.of(store.data);
      final fingerprint = sha256.convert(List.filled(32, 4)).toString();
      expect(await recover(version: 4), false);
      expect(await recover(version: 4, fingerprint: fingerprint), false);
      expect(store.data, before);
      expect(runtime.controls, isEmpty);
      expect(logs.join(), isNot(contains(fingerprint)));
    },
  );

  test(
    'different keys at the same version rotate, further rotations are rate limited',
    () async {
      final fingerprint = sha256.convert(List.filled(32, 5)).toString();
      expect(await recover(version: 4, fingerprint: fingerprint), true);
      expect(keys.keyVersionForGroup(chat.peerId), 5);
      await expectLater(recover(version: 5), completes);
      await expectLater(
        recover(version: 6),
        repairFailure(DiagnosticReason.groupKeyRepairCooldown),
      );
      expect(keys.keyVersionForGroup(chat.peerId), 5);
      now = now.add(const Duration(seconds: 30));
      expect(await recover(version: 6), true);
      expect(keys.keyVersionForGroup(chat.peerId), 7);
    },
  );

  test('membership change before writing refuses rotation', () async {
    final before = Map.of(store.data);
    await expectLater(
      recover(
        resolveChat: () {
          chat.memberPeerIds.remove('PRIVATE_OTHER');
          return chat;
        },
      ),
      repairFailure(DiagnosticReason.groupKeyRepairMembershipChanged),
    );
    expect(store.data, before);
    expect(runtime.controls, isEmpty);
  });

  test(
    'administrator, outsiders and invalid version jumps cannot rotate',
    () async {
      final before = Map.of(store.data);
      expect(await recover(requester: 'PRIVATE_STRANGER'), false);
      for (final version in [0, -1, 2000, GroupKeyService.maxSafeKeyVersion]) {
        expect(await recover(version: version), false);
      }
      expect(logs.join(), contains('group_key_repair_version_jump'));
      runtime.local = 'PRIVATE_OTHER';
      chat.adminPeerIds = [runtime.local];
      expect(await recover(), false);
      expect(store.data, before);
      expect(runtime.controls, isEmpty);
    },
  );

  test(
    'partial distribution and restart replay reuse the committed key',
    () async {
      runtime.failAt = 1;
      await expectLater(recover(), throwsA(isA<TimeoutException>()));
      final committed = keys.keyForGroup(chat.peerId);
      expect(keys.keyVersionForGroup(chat.peerId), 13);
      expect(jsonDecode(logs.last)['reason_code'], 'network_timeout');
      runtime.failAt = null;
      flow = ChatGroupFlowService(
        facade: runtime,
        groupKeyService: keys,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => runtime.peerId,
        ),
        nextLocalMessageId: () => 'local',
      );
      expect(await recover(), true);
      expect(keys.keyForGroup(chat.peerId), committed);
      expect(keys.keyVersionForGroup(chat.peerId), 13);
      expect(
        runtime.controls.map((c) => c['groupKey']),
        everyElement(committed),
      );
      expect(runtime.targets, [
        'PRIVATE_MEMBER',
        'PRIVATE_MEMBER',
        'PRIVATE_OTHER',
      ]);
    },
  );

  test('only one concurrent repair mutates and distributes', () async {
    runtime.gate = Completer<void>();
    final first = recover();
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      recover(),
      repairFailure(DiagnosticReason.groupKeyRepairInFlight),
    );
    runtime.gate!.complete();
    expect(await first, true);
    expect(keys.keyVersionForGroup(chat.peerId), 13);
    expect(runtime.controls, hasLength(2));
  });
}
