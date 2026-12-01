// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import 'package:peerlink/features/chat/application/chat_inbound_service.dart';
import 'package:peerlink/features/chat/domain/message.dart';

/// Common application owner for durable inbound chat processing.
///
/// It deliberately has no runtime, UI or subscription dependency. Foreground
/// and headless compositions supply the same cohesive persistence/group/media
/// ports and invoke [handle] only after reliable-envelope validation/decrypt.
class ChatInboundApplicationService {
  const ChatInboundApplicationService({
    InboundExecution? execution,
    required ChatInboundService inboundService,
    required ChatInboundApplicationPorts ports,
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
    Future<void> Function()? prepare,
    Future<void> Function()? finish,
    Future<void> Function(ChatMessage, IncomingChatDispatch)? prepareBounded,
  }) : _execution = execution,
       _inboundService = inboundService,
       _ports = ports,
       _showMessageNotification = showMessageNotification,
       _prepare = prepare,
       _finish = finish,
       _prepareBounded = prepareBounded;

  final ChatInboundService _inboundService;
  final InboundExecution? _execution;
  final ChatInboundApplicationPorts _ports;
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
  final Future<void> Function()? _prepare;
  final Future<void> Function()? _finish;
  final Future<void> Function(ChatMessage, IncomingChatDispatch)?
  _prepareBounded;

  Future<void> handle(ChatMessage message) async {
    _execution?.check();
    if (_execution != null) {
      final dispatch = _inboundService.inboundClassifier
          .classifyIncomingMessage(message);
      await _prepareBounded?.call(message, dispatch);
      if (dispatch is! IncomingDisplayableDispatch &&
          dispatch is! IncomingDirectBlobRefDispatch &&
          dispatch is! IncomingGroupMessageDispatch &&
          dispatch is! IncomingGroupSecureDispatch &&
          !(_prepareBounded != null &&
              (dispatch is IncomingGroupKeyDispatch ||
                  dispatch is IncomingProfileUsernameDispatch ||
                  dispatch is IncomingMessageReceiptDispatch))) {
        throw const InboundStopped(InboundRunStatus.retryRequired);
      }
    }
    await _traceStep(
      DiagnosticEventCode.chatInboundAdmission,
      DiagnosticStage.read,
      () async => _prepare?.call(),
    );
    _execution?.check();
    await _traceStep(
      DiagnosticEventCode.chatInboundDispatch,
      DiagnosticStage.dispatch,
      () => _inboundService.handleIncomingMessage(
        message,
        deferRejected: _execution != null,
        handleIncomingGroupInvite: (msg, payload) =>
            _ports.handleIncomingGroupInvite(msg, payload: payload),
        handleIncomingGroupKey: (msg, payload) =>
            _ports.handleIncomingGroupKey(msg, payload: payload),
        handleIncomingGroupKeyAck: _ports.handleIncomingGroupKeyAck,
        handleIncomingGroupKeyRequest: (msg, payload) =>
            _ports.handleIncomingGroupKeyRequest(msg, payload: payload),
        handleIncomingGroupDelete: (msg, payload) =>
            _ports.handleIncomingGroupDelete(msg, payload: payload),
        handleIncomingGroupChatDelete: (msg, payload) =>
            _ports.handleIncomingGroupChatDelete(msg, payload: payload),
        handleIncomingGroupMembersUpdate: (msg, payload) =>
            _ports.handleIncomingGroupMembersUpdate(msg, payload: payload),
        handleIncomingGroupMessage: (msg, payload) =>
            _ports.handleIncomingGroupMessage(msg, payload: payload),
        handleIncomingGroupSecureMessage: (msg, payload) =>
            _ports.handleIncomingGroupSecureMessage(msg, payload: payload),
        handleIncomingDirectBlobRef: _ports.handleIncomingDirectBlobRef,
        handleIncomingMessageReceipt: _ports.handleIncomingMessageReceipt,
        removeMessageWithMediaCleanup: _ports.removeMessageWithMediaCleanup,
        removeMessageByAuthorWithMediaCleanup:
            _ports.removeMessageByAuthorWithMediaCleanup,
        isGroupDeletePayload: _ports.isGroupDeletePayload,
        setStatus: _ports.setStatus,
        appendMessage: _ports.appendMessage,
        unreadMessagesCount: _ports.unreadMessagesCount,
        notifyMessageUpdated: _ports.notifyMessageUpdated,
        notifyNewMessage: _ports.notifyNewMessage,
        showMessageNotification: _showMessageNotification,
      ),
    );
    _execution?.check();
    await _traceStep(
      DiagnosticEventCode.chatInboundFinalize,
      DiagnosticStage.persist,
      () async => _finish?.call(),
    );
  }

  Future<void> _traceStep(
    DiagnosticEventCode code,
    DiagnosticStage stage,
    Future<void> Function() operation,
  ) => (_execution?.diagnostic ?? AppFileLogger.context).trace(
    code,
    DiagnosticComponent.chat,
    stage,
    operation,
  );
}

/// Cohesive inbound ports. Their implementations own persistence, group
/// crypto/control and media metadata; this service never owns UI state.
class ChatInboundApplicationPorts {
  const ChatInboundApplicationPorts({
    required this.isGroupDeletePayload,
    required this.handleIncomingGroupInvite,
    required this.handleIncomingGroupKey,
    this.handleIncomingGroupKeyAck,
    required this.handleIncomingGroupKeyRequest,
    required this.handleIncomingGroupDelete,
    required this.handleIncomingGroupChatDelete,
    required this.handleIncomingGroupMembersUpdate,
    required this.handleIncomingGroupMessage,
    required this.handleIncomingGroupSecureMessage,
    required this.handleIncomingDirectBlobRef,
    required this.handleIncomingMessageReceipt,
    required this.removeMessageWithMediaCleanup,
    required this.removeMessageByAuthorWithMediaCleanup,
    required this.setStatus,
    required this.appendMessage,
    required this.unreadMessagesCount,
    required this.notifyMessageUpdated,
    required this.notifyNewMessage,
  });

  final bool Function(String text) isGroupDeletePayload;
  final Future<void> Function(ChatMessage, IncomingGroupKeyAckDispatch)?
  handleIncomingGroupKeyAck;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupInvitePayload? payload,
  })
  handleIncomingGroupInvite;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupKeyPayload? payload,
  })
  handleIncomingGroupKey;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupKeyRequestPayload? payload,
  })
  handleIncomingGroupKeyRequest;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupDeletePayload? payload,
  })
  handleIncomingGroupDelete;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupChatDeletePayload? payload,
  })
  handleIncomingGroupChatDelete;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupMembersPayload? payload,
  })
  handleIncomingGroupMembersUpdate;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupMessagePayload? payload,
  })
  handleIncomingGroupMessage;
  final Future<void> Function(
    ChatMessage msg, {
    IncomingGroupSecurePayload? payload,
  })
  handleIncomingGroupSecureMessage;
  final Future<void> Function(ChatMessage msg, IncomingBlobRefPayload blobRef)
  handleIncomingDirectBlobRef;
  final Future<void> Function(IncomingMessageReceiptPayload payload)
  handleIncomingMessageReceipt;
  final Future<bool> Function(String peerId, String messageId)
  removeMessageWithMediaCleanup;
  final Future<bool> Function(
    String peerId,
    String messageId,
    String authorPeerId,
  )
  removeMessageByAuthorWithMediaCleanup;
  final void Function(
    String peerId,
    ChatConnectionStatus status, {
    String? error,
  })
  setStatus;
  final Future<void> Function(String peerId, Message message) appendMessage;
  final int Function() unreadMessagesCount;
  final void Function(String peerId) notifyMessageUpdated;
  final void Function(ChatMessage msg) notifyNewMessage;
}
