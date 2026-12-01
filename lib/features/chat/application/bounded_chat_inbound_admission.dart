// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:typed_data';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/moderation/application/access_policy_api.dart';
import 'package:peerlink/features/moderation/application/access_policy_models.dart';
import 'chat_controller_models.dart';

/// Existing-only subset of an already-admitted storage lifetime. Implementations
/// must cap records before copying/decoding; never discover or migrate state.
abstract interface class BoundedChatLocalState {
  void beginMessage(String messageId);
  void selectMessageId(String messageId);
  Future<Chat?> selectChat(String peerId, {required bool group});
  bool isGroupDeleted(String groupId);
  Future<Message?> findMessage(String peerId, String messageId);
}

/// Chat application admission for authenticated Reliable envelopes. Durable
/// effects remain with existing group/receipt owners; rejection means no ACK.
class BoundedChatInboundAdmission {
  const BoundedChatInboundAdmission({
    required this.state,
    required this.keys,
    required this.accessControl,
    required this.localPeerId,
    required this.execution,
    this.refreshPolicy,
  });
  final BoundedChatLocalState state;
  final GroupKeyService keys;
  final AccessPolicyApi accessControl;
  final String localPeerId;
  final InboundExecution execution;
  final Future<void> Function(String peerId)? refreshPolicy;

  /// Authenticated Reliable dispatch only. State is a request-local subset of
  /// the already-admitted storage owner, never a second group/session engine.
  Future<void> prepare(ChatMessage message, IncomingChatDispatch dispatch) =>
      execution.diagnostic.trace(
        DiagnosticEventCode.chatInboundAdmission,
        DiagnosticComponent.chat,
        DiagnosticStage.admission,
        () => _prepare(message, dispatch),
      );

  Future<void> _prepare(
    ChatMessage message,
    IncomingChatDispatch dispatch,
  ) async {
    execution.check();
    state.beginMessage(message.id);
    final source = (message.senderPeerId ?? message.peerId).trim();
    final local = localPeerId;
    if (source.isEmpty || source == local) _defer();
    await execution.diagnostic.trace(
      DiagnosticEventCode.chatInboundAdmission,
      DiagnosticComponent.chat,
      DiagnosticStage.read,
      () async => refreshPolicy?.call(source),
      checkpoint: DiagnosticCheckpoint.chatPolicy,
    );
    execution.check();
    // Every dispatch needs an explicit decision before bounded local reads.
    final unsupported = switch (dispatch) {
      IncomingDisplayableDispatch() ||
      IncomingDirectBlobRefDispatch() ||
      IncomingGroupMessageDispatch() ||
      IncomingGroupSecureDispatch() ||
      IncomingGroupKeyDispatch() ||
      IncomingProfileUsernameDispatch() ||
      IncomingMessageReceiptDispatch() => null,
      IncomingIgnoredDispatch() => _rejectAt(
        DiagnosticCheckpoint.chatControlIgnored,
        DiagnosticReason.inboundDispatchIgnored,
      ),
      // Ordinary app sync handles these controls. Keep them pending on Relay
      // while the extension processes further envelopes in its original budget.
      IncomingGroupKeyRequestDispatch() => _rejectAt(
        DiagnosticCheckpoint.chatControlGroupKeyRequest,
        DiagnosticReason.inboundGroupKeyRequestDeferred,
      ),
      IncomingGroupKeyAckDispatch() => _rejectAt(
        DiagnosticCheckpoint.chatControlGroupKeyAck,
        DiagnosticReason.inboundGroupKeyAckDeferred,
      ),
      IncomingDeleteDispatch() => DiagnosticCheckpoint.chatControlDelete,
      IncomingProfileAvatarDispatch() =>
        DiagnosticCheckpoint.chatControlProfileAvatar,
      IncomingProfileAvatarRemoveDispatch() =>
        DiagnosticCheckpoint.chatControlProfileAvatarRemove,
      IncomingProfileAvatarQueryDispatch() =>
        DiagnosticCheckpoint.chatControlProfileAvatarQuery,
      IncomingGroupInviteDispatch() =>
        DiagnosticCheckpoint.chatControlGroupInvite,
      IncomingGroupDeleteDispatch() =>
        DiagnosticCheckpoint.chatControlGroupDelete,
      IncomingGroupChatDeleteDispatch() =>
        DiagnosticCheckpoint.chatControlGroupChatDelete,
      IncomingGroupMembersDispatch() =>
        DiagnosticCheckpoint.chatControlGroupMembers,
      IncomingAccountPairRequestDispatch() =>
        DiagnosticCheckpoint.chatControlAccountPairRequest,
      IncomingAccountPairApprovalDispatch() =>
        DiagnosticCheckpoint.chatControlAccountPairApproval,
      IncomingAccountPairRejectionDispatch() =>
        DiagnosticCheckpoint.chatControlAccountPairRejection,
      IncomingAccountMembershipUpdateDispatch() =>
        DiagnosticCheckpoint.chatControlAccountMembership,
    };
    if (unsupported != null) {
      _rejectAt(unsupported, DiagnosticReason.inboundDispatchUnsupported);
    }
    final groupId = switch (dispatch) {
      IncomingGroupKeyDispatch(:final payload) => payload.groupId,
      IncomingGroupSecureDispatch(:final payload) => payload.groupId,
      IncomingGroupMessageDispatch(:final payload) => payload.groupId,
      IncomingMessageReceiptDispatch(:final payload) when payload.isGroup =>
        payload.chatId,
      _ => null,
    };
    final type = groupId != null
        ? (dispatch is IncomingGroupKeyDispatch
              ? IncomingInteractionType.groupControl
              : dispatch is IncomingMessageReceiptDispatch
              ? IncomingInteractionType.messageReceipt
              : IncomingInteractionType.groupContent)
        : dispatch is IncomingProfileUsernameDispatch
        ? IncomingInteractionType.profile
        : dispatch is IncomingMessageReceiptDispatch
        ? IncomingInteractionType.messageReceipt
        : dispatch is IncomingDirectBlobRefDispatch
        ? IncomingInteractionType.directMedia
        : IncomingInteractionType.directMessage;
    if (accessControl.evaluateIncoming(peerId: source, type: type) !=
        IncomingInteractionDecision.allow) {
      _defer(DiagnosticReason.permissionDenied);
    }
    final peer = groupId ?? source;
    if (groupId == null && message.peerId != source) {
      _rejectAt(
        DiagnosticCheckpoint.chatDirectScope,
        DiagnosticReason.inboundScopeMismatch,
      );
    }
    if (Chat.isGroupLikePeerId(message.peerId) && message.peerId != groupId) {
      _rejectAt(
        DiagnosticCheckpoint.chatGroupScope,
        DiagnosticReason.inboundScopeMismatch,
      );
    }
    if (dispatch is IncomingDisplayableDispatch &&
        message.text.startsWith('__peerlink_')) {
      _rejectAt(
        DiagnosticCheckpoint.chatReservedText,
        DiagnosticReason.inboundTextReserved,
      );
    }
    final chat = await execution.diagnostic.trace(
      DiagnosticEventCode.chatInboundAdmission,
      DiagnosticComponent.chat,
      DiagnosticStage.read,
      () => state.selectChat(peer, group: groupId != null),
      checkpoint: DiagnosticCheckpoint.chatLocalState,
    );
    execution.check();
    if (groupId != null) {
      if (chat == null) _defer(DiagnosticReason.notFound);
      if (!chat.isGroup ||
          state.isGroupDeleted(groupId) ||
          !chat.memberPeerIds.contains(local) ||
          !chat.memberPeerIds.contains(source)) {
        // This refusal precedes all durable effects and key reads. Retain the
        // envelope without ACK; independent envelopes still undergo admission.
        _rejectAt(
          DiagnosticCheckpoint.chatGroupMembership,
          DiagnosticReason.inboundGroupMembershipDenied,
        );
      }
      await execution.diagnostic.trace(
        DiagnosticEventCode.chatInboundAdmission,
        DiagnosticComponent.chat,
        DiagnosticStage.read,
        () => keys.loadCurrentKey(groupId),
        checkpoint: DiagnosticCheckpoint.chatGroupKey,
      );
      if (dispatch case IncomingGroupKeyDispatch(:final payload)) {
        if (!chat.canModerate(source) ||
            payload.raw['ownerPeerId'] != chat.ownerPeerId ||
            payload.raw['keyVersion'] is! int ||
            payload.keyVersion <= 0) {
          _defer();
        }
        Uint8List decoded;
        try {
          decoded = base64Decode(payload.groupKey);
        } catch (_) {
          _defer();
        }
        final historical = await keys.loadKey(groupId, payload.keyVersion);
        if (decoded.length != 32 ||
            (historical != null && historical != payload.groupKey) ||
            (payload.keyVersion == keys.keyVersionForGroup(groupId) &&
                payload.groupKey != keys.keyForGroup(groupId))) {
          _defer();
        }
      } else if (dispatch is IncomingGroupSecureDispatch &&
          keys.keyForGroup(groupId) == null) {
        execution.diagnose(InboundDiagnostic.decryptDeferred);
        _defer(DiagnosticReason.groupKeyUnavailable);
      }
    }
    if (dispatch case IncomingDirectBlobRefDispatch(:final blobRef)) {
      if (blobRef.chatPeerId != source ||
          blobRef.contentKind != 'media' ||
          (blobRef.fileName ?? '').isEmpty) {
        _defer();
      }
      state.selectMessageId(blobRef.messageId);
    }
    if (dispatch case IncomingMessageReceiptDispatch(:final payload)) {
      if (payload.senderPeerId != source ||
          payload.messageIds.length > 10 ||
          (!payload.isGroup && payload.chatId != local)) {
        _defer();
      }
      for (final id in payload.messageIds) {
        execution.check();
        final target = await state.findMessage(peer, id);
        if (target == null || target.incoming || target.senderPeerId != local) {
          _defer();
        }
      }
    }
    execution.check();
  }

  Never _defer([DiagnosticReason reason = DiagnosticReason.retryRequired]) =>
      throw InboundStopped(InboundRunStatus.retryRequired, reason: reason);

  /// Error-only observation inside the existing correlated admission workflow.
  /// The checkpoint is selected from dispatch types, never payload or IDs.
  Never _rejectAt(DiagnosticCheckpoint checkpoint, DiagnosticReason reason) {
    execution.diagnostic.event(
      DiagnosticEventCode.chatInboundAdmission,
      DiagnosticComponent.chat,
      DiagnosticStage.validation,
      DiagnosticResult.deferred,
      checkpoint: checkpoint,
      reason: reason,
    );
    _defer(reason);
  }
}
