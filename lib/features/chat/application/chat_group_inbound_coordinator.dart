// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/security/group_key_delivery.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_key_version_hint.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_classifier.dart';
import 'package:peerlink/features/chat/application/chat_inbound_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';

class ChatGroupInboundCoordinator {
  ChatGroupInboundCoordinator({
    bool bounded = false,
    this.confirmMemberLeave,
    required Future<void> Function({
      required String fromPeerId,
      required String message,
      required int badgeCount,
      String? chatId,
      String? messageId,
      String? senderPeerId,
      String? groupTitle,
    })
    showMessageNotification,
    required InboundGroupRuntimePort facade,
    required ChatInboundService inboundService,
    required ChatInboundClassifier inboundClassifier,
    required ChatSummaryService chatSummaryService,
    required ChatGroupFlowService groupFlowService,
    required GroupKeyService groupKeyService,
    required ChatOutboundCodec outboundCodec,
    required Map<String, Chat> chats,
    required bool Function(String groupId) isGroupDeleted,
    required Future<void> Function(String groupId) restoreDeletedGroup,
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<void> Function(String peerId, Message message)
    appendMessage,
    required Future<bool> Function(
      String peerId,
      String messageId,
      String authorPeerId,
    )
    removeMessageByAuthorWithMediaCleanup,
    required void Function(String peerId) notifyMessageUpdated,
    required void Function(ChatMessage msg) notifyNewMessage,
    required int Function() unreadMessagesCount,
    required Future<String?> Function(String text) decryptGroupText,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List encryptedBytes,
    })
    decryptGroupBytes,
    required Future<Uint8List> Function({
      required String groupId,
      required Uint8List encryptedBytes,
    })
    decodeGroupBlobBytes,
    required Future<void> Function({
      required Chat groupChat,
      required Uint8List bytes,
      required String mimeType,
      required int updatedAtMs,
    })
    saveGroupAvatarBytes,
    required Future<void> Function(
      Chat chat, {
      required List<String> recipients,
    })
    rotateGroupKey,
    required Future<void> Function(Chat chat) syncGroupMembershipWithRelay,
    required Future<void> Function({
      required Chat groupChat,
      required List<String> recipients,
      required String action,
      required List<String> changedPeerIds,
      String? avatarBlobId,
      String? avatarMimeType,
      int? avatarFileSizeBytes,
      int? avatarUpdatedAtMs,
    })
    broadcastGroupMembersUpdate,
    required Future<void> Function(
      String peerId, {
      bool rememberDeletedGroup,
      String? deletedByPeerId,
    })
    deleteChatLocal,
    required Future<String?> Function({
      required String groupId,
      required String blobId,
      List<String>? relayServers,
      String? fallback,
    })
    restoreGroupBlobText,
    required void Function(Message message, {required bool isGroup, bool force})
    restoreMediaInBackground,
  }) : _bounded = bounded,
       _showMessageNotification = showMessageNotification,
       _facade = facade,
       _inboundService = inboundService,
       _inboundClassifier = inboundClassifier,
       _chatSummaryService = chatSummaryService,
       _groupFlowService = groupFlowService,
       _groupKeyService = groupKeyService,
       _outboundCodec = outboundCodec,
       _chats = chats,
       _isGroupDeleted = isGroupDeleted,
       _restoreDeletedGroup = restoreDeletedGroup,
       _persistChatSummary = persistChatSummary,
       _appendMessage = appendMessage,
       _removeMessageByAuthorWithMediaCleanup =
           removeMessageByAuthorWithMediaCleanup,
       _notifyMessageUpdated = notifyMessageUpdated,
       _notifyNewMessage = notifyNewMessage,
       _unreadMessagesCount = unreadMessagesCount,
       _decryptGroupText = decryptGroupText,
       _decryptGroupBytes = decryptGroupBytes,
       _decodeGroupBlobBytes = decodeGroupBlobBytes,
       _saveGroupAvatarBytes = saveGroupAvatarBytes,
       _rotateGroupKey = rotateGroupKey,
       _syncGroupMembershipWithRelay = syncGroupMembershipWithRelay,
       _broadcastGroupMembersUpdate = broadcastGroupMembersUpdate,
       _deleteChatLocal = deleteChatLocal,
       _restoreGroupBlobText = restoreGroupBlobText,
       _restoreMediaInBackground = restoreMediaInBackground;

  final InboundGroupRuntimePort _facade;
  final bool _bounded;
  final Future<void> Function(String, String)? confirmMemberLeave;
  final Map<(String, String, DiagnosticReason), DateTime>
  _deferredRecoveryReports = {};
  final Future<void> Function({
    required String fromPeerId,
    required String message,
    required int badgeCount,
    String? chatId,
    String? messageId,
    String? senderPeerId,
    String? groupTitle,
  })
  _showMessageNotification;
  final ChatInboundService _inboundService;
  final ChatInboundClassifier _inboundClassifier;
  final ChatSummaryService _chatSummaryService;
  final ChatGroupFlowService _groupFlowService;
  final GroupKeyService _groupKeyService;
  final ChatOutboundCodec _outboundCodec;
  final Map<String, Chat> _chats;
  final bool Function(String groupId) _isGroupDeleted;
  final Future<void> Function(String groupId) _restoreDeletedGroup;
  final Future<void> Function(Chat chat) _persistChatSummary;
  final Future<void> Function(String peerId, Message message) _appendMessage;
  final Future<bool> Function(
    String peerId,
    String messageId,
    String authorPeerId,
  )
  _removeMessageByAuthorWithMediaCleanup;
  final void Function(String peerId) _notifyMessageUpdated;
  final void Function(ChatMessage msg) _notifyNewMessage;
  final int Function() _unreadMessagesCount;
  final Future<String?> Function(String text) _decryptGroupText;
  final Future<Uint8List?> Function({
    required String groupId,
    required Uint8List encryptedBytes,
  })
  _decryptGroupBytes;
  final Future<Uint8List> Function({
    required String groupId,
    required Uint8List encryptedBytes,
  })
  _decodeGroupBlobBytes;
  final Future<void> Function({
    required Chat groupChat,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
  })
  _saveGroupAvatarBytes;
  final Future<void> Function(Chat chat, {required List<String> recipients})
  _rotateGroupKey;
  final Future<void> Function(Chat chat) _syncGroupMembershipWithRelay;
  final Future<void> Function({
    required Chat groupChat,
    required List<String> recipients,
    required String action,
    required List<String> changedPeerIds,
    String? avatarBlobId,
    String? avatarMimeType,
    int? avatarFileSizeBytes,
    int? avatarUpdatedAtMs,
  })
  _broadcastGroupMembersUpdate;
  final Future<void> Function(
    String peerId, {
    bool rememberDeletedGroup,
    String? deletedByPeerId,
  })
  _deleteChatLocal;
  final Future<String?> Function({
    required String groupId,
    required String blobId,
    List<String>? relayServers,
    String? fallback,
  })
  _restoreGroupBlobText;
  final void Function(Message message, {required bool isGroup, bool force})
  _restoreMediaInBackground;

  Future<void> handleInvite(
    ChatMessage msg, {
    IncomingGroupInvitePayload? payload,
  }) async {
    final invite =
        payload ?? _inboundClassifier.normalizeGroupInvitePayload(msg.text);
    if (invite == null) return;
    await _loadGroupForControl(invite.groupId);
    return _inboundService.handleIncomingGroupInvite(
      msg,
      payload: invite,
      normalizePayload: _inboundClassifier.normalizeGroupInvitePayload,
      isGroupDeleted: _isGroupDeleted,
      restoreDeletedGroup: _restoreDeletedGroup,
      chats: _chats,
      appendMessage: _appendMessage,
      notifyMessageUpdated: _notifyMessageUpdated,
      localPeerId: _facade.peerId,
      requestInviter: (chat, inviter) {
        if (chat.canManageParticipants(inviter)) {
          return _facade.sendControlMessage(
            inviter,
            kind: 'groupKeyRequest',
            text: _outboundCodec.encodeGroupKeyRequestPayload(
              groupId: chat.peerId,
              ownerPeerId: chat.ownerPeerId!,
              failedMessageId: msg.id,
            ),
          );
        }
        return _facade.sendControlMessage(
          chat.ownerPeerId!,
          kind: 'groupMembers',
          text: _outboundCodec.encodeGroupMembersPayload(
            groupChat: chat,
            action: 'request_inviter',
            changedPeerIds: [inviter],
            memberPeerIds: [],
          ),
        );
      },
    );
  }

  Future<void> handleKey(
    ChatMessage msg, {
    IncomingGroupKeyPayload? payload,
  }) async {
    final resolvedPayload =
        payload ?? _inboundClassifier.normalizeGroupKeyPayload(msg.text);
    if (resolvedPayload == null) return;
    if (_isGroupDeleted(resolvedPayload.groupId)) return;
    final groupChat =
        _chats[resolvedPayload.groupId] ??
        _chatSummaryService.knownGroupChat(resolvedPayload.groupId);
    if (groupChat == null || !groupChat.isGroup) {
      throw StateError('Group key authority unavailable');
    }
    if (groupChat.isGroup) {
      final sourcePeerId = _sourcePeerId(msg);
      final ownerPeerId = (groupChat.ownerPeerId ?? '').trim();
      final payloadOwnerPeerId =
          (resolvedPayload.raw['ownerPeerId'] as String? ?? '').trim();
      final members = groupChat.memberPeerIds
          .map((item) => item.trim())
          .toSet();
      final rejection = !members.contains(_facade.peerId)
          ? DiagnosticReason.groupRecipientNotMember
          : !members.contains(sourcePeerId)
          ? DiagnosticReason.groupKeySenderNotMember
          : !groupChat.canModerate(sourcePeerId)
          ? DiagnosticReason.groupKeySenderNotModerator
          : ownerPeerId.isEmpty
          ? DiagnosticReason.groupKeyOwnerMissing
          : payloadOwnerPeerId.isNotEmpty && payloadOwnerPeerId != ownerPeerId
          ? DiagnosticReason.groupKeyOwnerMismatch
          : null;
      if (rejection != null) {
        AppFileLogger.context.event(
          DiagnosticEventCode.groupKeyRecovery,
          DiagnosticComponent.chat,
          DiagnosticStage.validation,
          DiagnosticResult.deferred,
          reason: rejection,
          checkpoint: DiagnosticCheckpoint.groupKeyControl,
        );
        final roster = resolvedPayload.raw['epochMembers'];
        if ((rejection == DiagnosticReason.groupKeySenderNotModerator ||
                rejection == DiagnosticReason.groupKeySenderNotMember) &&
            resolvedPayload.raw['requestAck'] == true &&
            msg.peerId == sourcePeerId &&
            ownerPeerId == payloadOwnerPeerId &&
            roster is List &&
            roster.contains(sourcePeerId) &&
            roster.contains(_facade.peerId)) {
          throw GroupKeyRepairException(rejection);
        }
        return;
      }
    }
    final roster = resolvedPayload.raw['epochMembers'];
    if (resolvedPayload.raw['requestAck'] == true &&
        (msg.peerId != msg.senderPeerId ||
            msg.senderPeerId != resolvedPayload.raw['senderPeerId'] ||
            roster != null &&
                (roster is! List ||
                    roster.length > (_bounded ? 64 : 4096) ||
                    !roster.contains(_facade.peerId) ||
                    !roster.contains(msg.senderPeerId) ||
                    roster.any(
                      (v) => v is! String || v.isEmpty || v.length > 1024,
                    ) ||
                    roster.toSet().length != roster.length))) {
      throw const GroupKeyRepairException(DiagnosticReason.invalidEnvelope);
    }
    try {
      await _inboundService.handleIncomingGroupKey(
        msg,
        payload: resolvedPayload,
        normalizePayload: _inboundClassifier.normalizeGroupKeyPayload,
        isGroupDeleted: _isGroupDeleted,
        applyIncomingGroupKey:
            ({
              required groupId,
              required groupKeyBase64,
              required keyVersion,
            }) => _groupKeyService.applyIncomingGroupKey(
              groupId: groupId,
              groupKeyBase64: groupKeyBase64,
              keyVersion: keyVersion,
              requireCompareAndSet: _bounded,
            ),
      );
    } on StateError catch (error) {
      if (_bounded ||
          classifyDiagnosticError(error) !=
              DiagnosticReason.groupKeyVersionConflict) {
        rethrow;
      }
      final current = await _groupKeyService.loadCurrentKeyPair(
        resolvedPayload.groupId,
      );
      if (current == null || current.version < resolvedPayload.keyVersion) {
        rethrow;
      }
      if (current.version > resolvedPayload.keyVersion) {
        AppFileLogger.context.event(
          DiagnosticEventCode.groupKeyRecovery,
          DiagnosticComponent.chat,
          DiagnosticStage.validation,
          DiagnosticResult.success,
          checkpoint: DiagnosticCheckpoint.groupKeyControl,
          reason: DiagnosticReason.groupKeyHistoricalRetained,
        );
        return;
      }
      final chat = _recoveryChat(resolvedPayload.groupId);
      final source = _sourcePeerId(msg);
      if (chat == null ||
          !chat.memberPeerIds.contains(_facade.peerId) ||
          !chat.canManageParticipants(source) ||
          chat.ownerPeerId != groupChat.ownerPeerId) {
        rethrow;
      }
      final repaired = chat.isOwner(_facade.peerId)
          ? await _groupFlowService.recoverGroupKeyForMember(
              chat,
              requesterPeerId: source,
              reportedVersion: resolvedPayload.keyVersion,
              reportedFingerprint: ChatGroupFlowService.keyFingerprint(
                resolvedPayload.groupKey,
              ),
              resolveChat: () => _recoveryChat(resolvedPayload.groupId),
            )
          : await _groupFlowService.requestCurrentGroupKey(
              chat,
              failedMessageId: msg.id,
              failedSenderPeerId: source,
              resolveChat: () => _recoveryChat(resolvedPayload.groupId),
            );
      if (!repaired) rethrow;
      return;
    }
    if (resolvedPayload.raw['requestAck'] == true) {
      await _groupFlowService.acceptStoredKey(
        groupChat,
        _sourcePeerId(msg),
        resolvedPayload.keyVersion,
        resolvedPayload.groupKey,
        issuedMembers: (roster as List?)?.cast<String>(),
      );
    }
    _groupFlowService.forgetRecoveredVersion(
      resolvedPayload.groupId,
      resolvedPayload.keyVersion,
    );
    if (!_bounded) {
      _notifyMessageUpdated(resolvedPayload.groupId);
      final waiting = MissingGroupBlobKey(
        resolvedPayload.keyVersion,
      ).transferStatus;
      for (final message in groupChat.messages.where(
        (m) => m.incoming && m.transferStatus == waiting,
      )) {
        _restoreMediaInBackground(message, isGroup: true, force: true);
      }
    }
  }

  Future<void> handleAck(
    ChatMessage msg,
    IncomingGroupKeyAckDispatch ack,
  ) async {
    final result = await AppFileLogger.context.child().trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.persist,
      () async {
        if (_sourcePeerId(msg) != ack.sender || msg.peerId != ack.sender) {
          return KeyAckResult.rejected;
        }
        final chat = await _chatSummaryService.readCurrentGroupAuthority(
          ack.groupId,
        );
        if (chat == null || !chat.canModerate(_facade.peerId)) {
          throw const GroupKeyRepairException(
            DiagnosticReason.permissionDenied,
          );
        }
        if (!chat.isGroup || !chat.memberPeerIds.contains(_facade.peerId)) {
          return KeyAckResult.rejected;
        }
        final ledger = _groupKeyService.deliveryStore;
        if (ledger == null) return KeyAckResult.rejected;
        return ledger.recordAck((
          groupId: ack.groupId,
          version: ack.version,
          peer: ack.sender,
          fingerprint: ack.fingerprint,
          ack: false,
        ), activeMember: chat.memberPeerIds.contains(ack.sender));
      },
      checkpoint: DiagnosticCheckpoint.groupKeyAckValidation,
      outcome: (result) => result == KeyAckResult.confirmed
          ? DiagnosticResult.success
          : DiagnosticResult.deferred,
      reason: (result) => switch (result) {
        KeyAckResult.confirmed => DiagnosticReason.none,
        KeyAckResult.deferred => DiagnosticReason.groupKeyAckDeferred,
        KeyAckResult.rejected => DiagnosticReason.groupKeyAckUnmatched,
      },
    );
    if (!_bounded && result == KeyAckResult.confirmed) {
      _notifyMessageUpdated(ack.groupId);
    }
  }

  Future<void> drainAcknowledgements(DateTime deadline) =>
      _groupFlowService.drainAcknowledgements(_recoveryChat, deadline);

  Future<void> handleDelete(
    ChatMessage msg, {
    IncomingGroupDeletePayload? payload,
  }) {
    return _inboundService.handleIncomingGroupDelete(
      msg,
      payload: payload,
      normalizePayload: _inboundClassifier.normalizeGroupDeletePayload,
      removeMessageByAuthorWithMediaCleanup:
          _removeMessageByAuthorWithMediaCleanup,
      notifyMessageUpdated: _notifyMessageUpdated,
    );
  }

  Future<void> handleChatDelete(
    ChatMessage msg, {
    IncomingGroupChatDeletePayload? payload,
  }) {
    return _inboundService.handleIncomingGroupChatDelete(
      msg,
      payload: payload,
      normalizePayload: _inboundClassifier.normalizeGroupChatDeletePayload,
      knownGroupOwnerPeerId: knownGroupOwnerPeerId,
      deleteChatLocal: _deleteChatLocal,
    );
  }

  Future<void> handleSecureMessage(
    ChatMessage msg, {
    IncomingGroupSecurePayload? payload,
  }) {
    return _inboundService.handleIncomingGroupSecureMessage(
      msg,
      payload: payload,
      normalizePayload: _inboundClassifier.normalizeGroupSecurePayload,
      isGroupDeleted: _isGroupDeleted,
      shouldRestoreDeletedGroup: (groupId) =>
          knownGroupOwnerPeerId(groupId) == _facade.peerId,
      restoreDeletedGroup: _restoreDeletedGroup,
      decryptGroupText: _decryptGroupText,
      handleGroupSecureDecryptFailed:
          ({required groupId, required sourcePeerId, required messageId}) =>
              handleSecureDecryptFailed(
                groupId: groupId,
                sourcePeerId: sourcePeerId,
                messageId: messageId,
                requestedKeyVersion: parseGroupKeyVersionHint(
                  (payload ??
                          _inboundClassifier.normalizeGroupSecurePayload(
                            msg.text,
                          ))
                      ?.raw['keyVersion'],
                ),
              ),
      chats: _chats,
      localPeerId: _facade.peerId,
      decodeIncomingBlobRefPayload:
          _inboundClassifier.decodeIncomingBlobRefPayload,
      handleIncomingGroupBlobRef:
          (
            msg, {
            required groupId,
            required groupChat,
            required existingGroupChat,
            required blobRef,
            required notificationSenderLabel,
          }) => handleBlobRef(
            msg,
            groupId: groupId,
            groupChat: groupChat,
            existingGroupChat: existingGroupChat,
            blobRef: blobRef,
            notificationSenderLabel: notificationSenderLabel,
          ),
      persistChatSummary: _persistChatSummary,
      appendMessage: _appendMessage,
      notifyMessageUpdated: _notifyMessageUpdated,
      notifyNewMessage: _notifyNewMessage,
      unreadMessagesCount: _unreadMessagesCount,
      showMessageNotification: _showMessageNotification,
    );
  }

  Future<void> handleMessage(
    ChatMessage msg, {
    IncomingGroupMessagePayload? payload,
  }) {
    return _inboundService.handleIncomingGroupMessage(
      msg,
      payload: payload,
      normalizePayload: _inboundClassifier.normalizeGroupMessagePayload,
      isGroupDeleted: _isGroupDeleted,
      restoreDeletedGroup: _restoreDeletedGroup,
      chats: _chats,
      localPeerId: _facade.peerId,
      decodeIncomingBlobRefPayload:
          _inboundClassifier.decodeIncomingBlobRefPayload,
      handleIncomingGroupBlobRef:
          (
            msg, {
            required groupId,
            required groupChat,
            required existingGroupChat,
            required blobRef,
            required notificationSenderLabel,
          }) => handleBlobRef(
            msg,
            groupId: groupId,
            groupChat: groupChat,
            existingGroupChat: existingGroupChat,
            blobRef: blobRef,
            notificationSenderLabel: notificationSenderLabel,
          ),
      persistChatSummary: _persistChatSummary,
      appendMessage: _appendMessage,
      notifyMessageUpdated: _notifyMessageUpdated,
      notifyNewMessage: _notifyNewMessage,
      unreadMessagesCount: _unreadMessagesCount,
      showMessageNotification: _showMessageNotification,
    );
  }

  String? knownGroupOwnerPeerId(String groupId) {
    final chat = _chats[groupId];
    final chatOwner = chat?.ownerPeerId?.trim();
    if (chatOwner != null && chatOwner.isNotEmpty) {
      return chatOwner;
    }
    return _chatSummaryService.knownGroupOwnerPeerId(groupId);
  }

  void _reportDeferredKeyRecovery(
    String groupId,
    String sourcePeerId,
    DiagnosticReason reason,
  ) {
    if (!_bounded) {
      final now = DateTime.now();
      _deferredRecoveryReports.removeWhere((_, until) => !now.isBefore(until));
      final key = (groupId, sourcePeerId, reason);
      if (_deferredRecoveryReports.containsKey(key) ||
          _deferredRecoveryReports.length >= 256) {
        return;
      }
      _deferredRecoveryReports[key] = now.add(const Duration(seconds: 30));
    }
    AppFileLogger.context.event(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.recovery,
      DiagnosticResult.deferred,
      reason: reason,
      checkpoint: DiagnosticCheckpoint.groupKeyRequest,
    );
  }

  Future<void> handleSecureDecryptFailed({
    required String groupId,
    required String sourcePeerId,
    required String messageId,
    int? requestedKeyVersion,
  }) async {
    // Reuse the durable group hydration path before deciding that an
    // authorized responder is absent. Bounded NSE must not dispatch repairs.
    await _loadGroupForControl(groupId);
    final groupChat = _recoveryChat(groupId);
    if (groupChat == null || !groupChat.isGroup) {
      _reportDeferredKeyRecovery(
        groupId,
        sourcePeerId,
        DiagnosticReason.groupRecoveryUnknownGroup,
      );
      return;
    }
    final members = groupChat.memberPeerIds.map((item) => item.trim()).toSet();
    if (!members.contains(_facade.peerId) ||
        !members.contains(sourcePeerId) ||
        (!groupChat.isOwner(_facade.peerId) &&
            _groupFlowService
                .collectGroupKeyRecoveryResponders(groupChat)
                .isEmpty)) {
      _reportDeferredKeyRecovery(
        groupId,
        sourcePeerId,
        DiagnosticReason.groupRecoveryNoResponder,
      );
      return;
    }
    if (_bounded) {
      AppFileLogger.context.event(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.recovery,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.retryRequired,
        checkpoint: DiagnosticCheckpoint.groupKeyRequest,
      );
      return;
    }
    if (requestedKeyVersion != null &&
        await _groupKeyService.loadKey(groupId, requestedKeyVersion) != null) {
      _reportDeferredKeyRecovery(
        groupId,
        sourcePeerId,
        DiagnosticReason.authenticationFailure,
      );
      return;
    }
    final requested = await _groupFlowService.requestCurrentGroupKey(
      groupChat,
      failedMessageId: messageId,
      failedSenderPeerId: sourcePeerId,
      requestedKeyVersion: requestedKeyVersion,
      resolveChat: () => _recoveryChat(groupId),
    );
    if (!requested) return;
    AppFileLogger.log(
      '[chat_group] group key request sent after decrypt failed '
      'group=$groupId source=$sourcePeerId messageId=$messageId',
      name: 'chat',
    );
  }

  Future<void> handleKeyRequest(
    ChatMessage msg, {
    IncomingGroupKeyRequestPayload? payload,
  }) async {
    void refuse(DiagnosticReason reason) {
      AppFileLogger.context.event(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.validation,
        DiagnosticResult.deferred,
        reason: reason,
        checkpoint: DiagnosticCheckpoint.groupKeyRequest,
      );
    }

    final resolvedPayload =
        payload ?? _inboundClassifier.normalizeGroupKeyRequestPayload(msg.text);
    if (resolvedPayload == null) {
      refuse(DiagnosticReason.invalidEnvelope);
      return;
    }
    final groupId = resolvedPayload.groupId;
    final requesterPeerId = resolvedPayload.requesterPeerId.trim();
    final sourcePeerId = _sourcePeerId(msg);
    if (requesterPeerId.isEmpty || sourcePeerId != requesterPeerId) {
      refuse(DiagnosticReason.invalidEnvelope);
      AppFileLogger.log(
        '[chat_group] group key request drop reason=requester-mismatch '
        'group=$groupId source=$sourcePeerId requester=$requesterPeerId',
        name: 'chat',
      );
      return;
    }
    final groupChat =
        _chats[groupId] ?? _chatSummaryService.knownGroupChat(groupId);
    if (groupChat == null || !groupChat.isGroup) {
      refuse(DiagnosticReason.groupRecoveryUnknownGroup);
      AppFileLogger.log(
        '[chat_group] group key request drop reason=unknown-group '
        'group=$groupId requester=$requesterPeerId',
        name: 'chat',
      );
      return;
    }
    final ownerPeerId = (groupChat.ownerPeerId ?? '').trim();
    final members = groupChat.memberPeerIds
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet();
    if (!members.contains(requesterPeerId)) {
      refuse(DiagnosticReason.groupKeySenderNotMember);
      AppFileLogger.log(
        '[chat_group] group key request drop reason=requester-not-member '
        'group=$groupId requester=$requesterPeerId',
        name: 'chat',
      );
      return;
    }
    if (ownerPeerId.isEmpty ||
        resolvedPayload.ownerPeerId != ownerPeerId ||
        !members.contains(_facade.peerId) ||
        !groupChat.canModerate(_facade.peerId)) {
      refuse(
        ownerPeerId.isEmpty
            ? DiagnosticReason.groupKeyOwnerMissing
            : resolvedPayload.ownerPeerId != ownerPeerId
            ? DiagnosticReason.groupKeyOwnerMismatch
            : DiagnosticReason.groupRecoveryNoResponder,
      );
      AppFileLogger.log(
        '[chat_group] group key request drop reason=untrusted-responder '
        'group=$groupId requester=$requesterPeerId',
        name: 'chat',
      );
      return;
    }
    Chat? resolveChat() => _recoveryChat(groupId);
    if (resolvedPayload.requestedKeyVersion != null) {
      await _groupFlowService.resendCurrentGroupKey(
        groupChat,
        recipientPeerId: requesterPeerId,
        requestedKeyVersion: resolvedPayload.requestedKeyVersion,
        resolveChat: resolveChat,
      );
      return;
    }
    final reportedVersion = resolvedPayload.currentKeyVersion;
    if (reportedVersion != null &&
        !_bounded &&
        await _groupFlowService.recoverGroupKeyForMember(
          groupChat,
          requesterPeerId: requesterPeerId,
          reportedVersion: reportedVersion,
          reportedFingerprint: resolvedPayload.currentKeyFingerprint,
          resolveChat: resolveChat,
        )) {
      return;
    }
    final resent = await _groupFlowService.resendCurrentGroupKey(
      groupChat,
      recipientPeerId: requesterPeerId,
      resolveChat: resolveChat,
    );
    if (!resent) {
      AppFileLogger.log(
        '[chat_group] group key request skip reason=local-key-unavailable '
        'group=$groupId requester=$requesterPeerId',
        name: 'chat',
      );
      return;
    }
    final sender = resolvedPayload.failedSenderPeerId;
    if (!_bounded &&
        groupChat.isOwner(_facade.peerId) &&
        sender != null &&
        sender != requesterPeerId &&
        sender != _facade.peerId &&
        members.contains(sender)) {
      await _groupFlowService.resendCurrentGroupKey(
        groupChat,
        recipientPeerId: sender,
        ownerOnly: true,
        resolveChat: resolveChat,
      );
    }
    AppFileLogger.log(
      '[chat_group] group key request answered group=$groupId '
      'requester=$requesterPeerId failedMessageId=${resolvedPayload.failedMessageId}',
      name: 'chat',
    );
  }

  Chat? _recoveryChat(String groupId) => _isGroupDeleted(groupId)
      ? null
      : _chats[groupId] ?? _chatSummaryService.knownGroupChat(groupId);

  String _sourcePeerId(ChatMessage msg) {
    final senderPeerId = msg.senderPeerId?.trim();
    return senderPeerId == null || senderPeerId.isEmpty
        ? msg.peerId.trim()
        : senderPeerId;
  }

  Future<void> _loadGroupForControl(String groupId) async {
    if (_bounded || _chats.containsKey(groupId) || _isGroupDeleted(groupId)) {
      return;
    }
    final stored = _chatSummaryService.knownGroupChat(groupId);
    if (stored == null) return;
    final summary = await _chatSummaryService.summaryStore.get(groupId);
    if (_isGroupDeleted(groupId)) return;
    _chats.putIfAbsent(groupId, () {
      if (summary == null) return stored;
      final chat = Chat.fromJson(summary);
      _chatSummaryService.applyGroupMeta(chat);
      return chat;
    });
  }

  Future<void> handleMembersUpdate(
    ChatMessage msg, {
    IncomingGroupMembersPayload? payload,
  }) async {
    final update =
        payload ?? _inboundClassifier.normalizeGroupMembersPayload(msg.text);
    if (_bounded && update?.action == 'delegation_request') {
      throw const GroupKeyRepairException(DiagnosticReason.retryRequired);
    }
    if (update != null) {
      await _loadGroupForControl(update.groupId);
      if (update.action == 'set_admin' || update.action == 'remove_admin') {
        final stored = await _chatSummaryService.readCurrentGroupAuthority(
          update.groupId,
        );
        final loaded = _chats[update.groupId];
        if (stored != null &&
            loaded != null &&
            stored.delegationVersion > loaded.delegationVersion) {
          loaded
            ..ownerPeerId = stored.ownerPeerId
            ..memberPeerIds = stored.memberPeerIds
            ..adminPeerIds = stored.adminPeerIds
            ..delegationVersion = stored.delegationVersion
            ..adminDelegations = stored.adminDelegations;
        }
      }
    }
    await _inboundService.handleIncomingGroupMembersUpdate(
      msg,
      payload: update,
      normalizePayload: _inboundClassifier.normalizeGroupMembersPayload,
      isGroupDeleted: _isGroupDeleted,
      restoreDeletedGroup: _restoreDeletedGroup,
      chats: _chats,
      knownGroupOwnerPeerId: knownGroupOwnerPeerId,
      knownGroupAdminPeerIds: (groupId) =>
          (_chats[groupId] ?? _chatSummaryService.knownGroupChat(groupId))
              ?.adminPeerIds ??
          const <String>[],
      localPeerId: _facade.peerId,
      issueRelayGroupAdminDelegations: _facade.issueRelayGroupAdminDelegations,
      publishAdminDelegations: (chat) =>
          _groupFlowService.syncGroupMembershipWithRelay(
            chat,
            rotateDelegations: true,
            requireSuccess: true,
          ),
      encodeGroupMembersPayload: _outboundCodec.encodeGroupMembersPayload,
      sendControlMessage: _facade.sendControlMessage,
      persistChatSummary: (chat) async {
        await _persistChatSummary(chat);
        if (update?.action == 'set_admin') {
          await _groupFlowService.acknowledgeForNewModerators(
            chat,
            chat.adminPeerIds.toSet().intersection(
              update!.changedPeerIds.toSet(),
            ),
          );
        }
      },
      saveGroupAvatarBytes: _saveGroupAvatarBytes,
      downloadBlob: _facade.downloadBlob,
      decryptGroupBytes: _decryptGroupBytes,
      handleIncomingGroupLeave: (incomingMsg, {required payload}) =>
          handleLeave(incomingMsg, payload: payload),
      admitRoster: (group, previous, members, rawVersion) async {
        if (rawVersion == null) return;
        final version = parseGroupKeyVersionHint(rawVersion);
        if (version == null) {
          throw const GroupKeyRepairException(DiagnosticReason.invalidEnvelope);
        }
        await _groupKeyService.deliveryStore?.expectRoster(
          group,
          members,
          previousMembers: previous,
          membershipVersion: version,
        );
      },
      notifyMessageUpdated: _notifyMessageUpdated,
    );
  }

  Future<void> handleLeave(
    ChatMessage msg, {
    required IncomingGroupMembersPayload payload,
  }) {
    final chat = _recoveryChat(payload.groupId);
    final source = _sourcePeerId(msg);
    final confirm = confirmMemberLeave;
    if (confirm != null &&
        msg.peerId == source &&
        chat?.canRemoveParticipant(_facade.peerId, source) == true) {
      return confirm(payload.groupId, source);
    }
    return _inboundService.handleIncomingGroupLeave(
      msg,
      payload: payload,
      chats: _chats,
      localPeerId: _facade.peerId,
      persistChatSummary: _persistChatSummary,
      syncGroupMembershipWithRelay: _syncGroupMembershipWithRelay,
      rotateGroupKey: _rotateGroupKey,
      broadcastGroupMembersUpdate: _broadcastGroupMembersUpdate,
      notifyMessageUpdated: _notifyMessageUpdated,
    );
  }

  Future<void> handleBlobRef(
    ChatMessage msg, {
    required String groupId,
    required Chat groupChat,
    required Chat? existingGroupChat,
    required IncomingBlobRefPayload blobRef,
    required String notificationSenderLabel,
  }) {
    return _inboundService.handleIncomingGroupBlobRef(
      msg,
      groupId: groupId,
      groupChat: groupChat,
      existingGroupChat: existingGroupChat,
      blobRef: blobRef,
      notificationSenderLabel: notificationSenderLabel,
      localPeerId: _facade.peerId,
      restoreGroupBlobText: _restoreGroupBlobText,
      downloadBlob: _facade.downloadBlob,
      decodeGroupBlobBytes: _decodeGroupBlobBytes,
      saveGroupAvatarBytes: _saveGroupAvatarBytes,
      persistChatSummary: _persistChatSummary,
      groupBlobTransferId: _outboundCodec.groupBlobTransferId,
      appendMessage: _appendMessage,
      notifyMessageUpdated: _notifyMessageUpdated,
      restoreMediaInBackground: _restoreMediaInBackground,
      notifyNewMessage: _notifyNewMessage,
      unreadMessagesCount: _unreadMessagesCount,
      showMessageNotification: _showMessageNotification,
    );
  }
}
