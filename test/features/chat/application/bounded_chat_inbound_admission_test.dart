// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/application/bounded_chat_inbound_admission.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/moderation/application/access_policy_api.dart';
import 'package:peerlink/features/moderation/application/access_policy_models.dart';

class _LocalState implements BoundedChatLocalState {
  int selections = 0;
  Chat? selectedChat;
  bool deleted = false;
  @override
  bool isGroupDeleted(String groupId) => deleted;
  @override
  void beginMessage(String messageId) {}
  @override
  Future<Chat?> selectChat(String peerId, {required bool group}) async {
    selections++;
    return selectedChat;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected local effect');
}

class _Policy implements AccessPolicyApi {
  @override
  IncomingInteractionDecision evaluateIncoming({
    required String peerId,
    required IncomingInteractionType type,
  }) => IncomingInteractionDecision.allow;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected policy effect');
}

class _Keys implements GroupKeyStore {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected key effect');
}

void main() {
  test('rejected group content stays uncommitted and does not stop execution',
      () async {
    final records = <String>[];
    final logger = DiagnosticLogger(
      console: records.add,
      file: records.add,
      enabled: (_) => true,
    );
    final execution = InboundExecution(
      deadline: DateTime.now().add(const Duration(seconds: 18)),
      cancellation: InboundCancellation(),
      diagnostic: logger.context(),
    );
    final state = _LocalState()
      ..selectedChat = Chat(
        peerId: 'group:private',
        name: 'private',
        isGroup: true,
        memberPeerIds: ['local-private-peer'],
      );
    final admission = BoundedChatInboundAdmission(
      state: state,
      keys: GroupKeyService(_Keys()),
      accessControl: _Policy(),
      localPeerId: 'local-private-peer',
      execution: execution,
    );
    await expectLater(
      admission.prepare(
        ChatMessage(
          id: 'private-message',
          peerId: 'group:private',
          senderPeerId: 'removed-peer',
          text: 'PRIVATE_CANARY',
        ),
        const IncomingGroupMessageDispatch(
          IncomingGroupMessagePayload(
            groupId: 'group:private',
            groupMessageId: 'private-message',
            text: 'PRIVATE_CANARY',
            groupName: 'private',
            memberPeerIds: ['local-private-peer', 'removed-peer'],
            ownerPeerId: 'removed-peer',
            raw: {},
          ),
        ),
      ),
      throwsA(
        isA<InboundStopped>()
            .having((e) => e.status, 'status', InboundRunStatus.retryRequired)
            .having(
              (e) => e.diagnosticReason,
              'reason',
              DiagnosticReason.inboundGroupMembershipDenied,
            ),
      ),
    );
    expect(execution.check, returnsNormally);
    expect(state.selections, 1);
    expect(records.join(), contains('chat_group_membership'));
    expect(records.join(), isNot(contains('PRIVATE_CANARY')));
    expect(records.join(), isNot(contains('removed-peer')));
  });

  for (final scenario in [
    (const IncomingDeleteDispatch(), DiagnosticCheckpoint.chatControlDelete),
    (
      const IncomingProfileAvatarDispatch(),
      DiagnosticCheckpoint.chatControlProfileAvatar,
    ),
    (
      const IncomingProfileAvatarRemoveDispatch(),
      DiagnosticCheckpoint.chatControlProfileAvatarRemove,
    ),
    (
      const IncomingProfileAvatarQueryDispatch(),
      DiagnosticCheckpoint.chatControlProfileAvatarQuery,
    ),
    (const IncomingIgnoredDispatch(), DiagnosticCheckpoint.chatControlIgnored),
  ]) {
    test(
      'unsupported dispatch has typed checkpoint: ${scenario.$2.name}',
      () async {
        await verifyDenied(
          scenario.$1,
          scenario.$2,
          scenario.$1 is IncomingIgnoredDispatch
              ? DiagnosticReason.inboundDispatchIgnored
              : DiagnosticReason.inboundDispatchUnsupported,
        );
      },
    );
  }

  test('group key request defers with a dedicated diagnostic', () async {
    await verifyDenied(
      const IncomingGroupKeyRequestDispatch(
        IncomingGroupKeyRequestPayload(
          groupId: 'group:PRIVATE_CANARY',
          ownerPeerId: 'local-private-peer',
          requesterPeerId: 'private-peer',
          failedMessageId: 'private-message',
          requestedKeyVersion: 1,
          raw: {},
        ),
      ),
      DiagnosticCheckpoint.chatControlGroupKeyRequest,
      DiagnosticReason.inboundGroupKeyRequestDeferred,
    );
  });

  test('group key confirmation defers with a dedicated diagnostic', () async {
    await verifyDenied(
      IncomingGroupKeyAckDispatch(
        'group:PRIVATE_CANARY',
        1,
        'a' * 64,
        'private-peer',
      ),
      DiagnosticCheckpoint.chatControlGroupKeyAck,
      DiagnosticReason.inboundGroupKeyAckDeferred,
    );
  });

  test('direct scope mismatch remains denied with typed reason', () async {
    await verifyDenied(
      const IncomingDisplayableDispatch(),
      DiagnosticCheckpoint.chatDirectScope,
      DiagnosticReason.inboundScopeMismatch,
      source: 'other-private-peer',
    );
  });
  test('group-like direct scope remains denied with typed reason', () async {
    await verifyDenied(
      const IncomingDisplayableDispatch(),
      DiagnosticCheckpoint.chatGroupScope,
      DiagnosticReason.inboundScopeMismatch,
      peer: 'group:PRIVATE_CANARY',
    );
  });
  test('reserved text is never admitted or exported', () async {
    await verifyDenied(
      const IncomingDisplayableDispatch(),
      DiagnosticCheckpoint.chatReservedText,
      DiagnosticReason.inboundTextReserved,
      text: '__peerlink_PRIVATE_CANARY',
    );
  });
  test('sink failure does not bypass rejection or expose payload', () async {
    await verifyDenied(
      const IncomingProfileAvatarQueryDispatch(),
      DiagnosticCheckpoint.chatControlProfileAvatarQuery,
      DiagnosticReason.inboundDispatchUnsupported,
      failSink: true,
    );
  });
}

Future<void> verifyDenied(
  IncomingChatDispatch dispatch,
  DiagnosticCheckpoint checkpoint,
  DiagnosticReason reason, {
  String peer = 'private-peer',
  String? source,
  String text = 'PRIVATE_CANARY',
  bool failSink = false,
}) async {
  final records = <String>[];
  final logger = DiagnosticLogger(
    console: records.add,
    file: (line) {
      if (failSink) throw StateError('PRIVATE_CANARY');
      records.add(line);
    },
    enabled: (_) => true,
  );
  final execution = InboundExecution(
    deadline: DateTime.now().add(const Duration(seconds: 18)),
    cancellation: InboundCancellation(),
    diagnostic: logger.context(),
  );
  final state = _LocalState();
  final admission = BoundedChatInboundAdmission(
    state: state,
    keys: GroupKeyService(_Keys()),
    accessControl: _Policy(),
    localPeerId: 'local-private-peer',
    execution: execution,
  );
  await expectLater(
    admission.prepare(
      ChatMessage(
        id: 'private-message',
        peerId: peer,
        senderPeerId: source,
        text: text,
      ),
      dispatch,
    ),
    throwsA(
      isA<InboundStopped>()
          .having((e) => e.status, 'status', InboundRunStatus.retryRequired)
          .having((e) => e.diagnosticReason, 'reason', reason),
    ),
  );
  expect(state.selections, 0);
  final events = records.map(jsonDecode).whereType<Map>().toList();
  expect(
    events.any(
      (r) =>
          r['checkpoint'] == wire(checkpoint) &&
          r['reason_code'] == wire(reason) &&
          r['event_code'] == 'CHAT_INBOUND_ADMISSION' &&
          r['stage'] == 'validation' &&
          r['result'] == 'deferred',
    ),
    true,
  );
  expect(
    events.every(
      (r) =>
          r['operation_id'] == execution.diagnostic.operationId &&
          r['run_id'] == execution.diagnostic.runId &&
          r['process_role'] == 'nse',
    ),
    true,
  );
  for (final secret in [
    'PRIVATE_CANARY',
    peer,
    source,
    'private-message',
    'local-private-peer',
  ].whereType<String>()) {
    expect(records.join(), isNot(contains(secret)));
  }
}

String wire(Enum value) => value.name.replaceAllMapped(
  RegExp('[A-Z]'),
  (match) => '_${match[0]!.toLowerCase()}',
);
