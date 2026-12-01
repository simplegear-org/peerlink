// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import '../domain/verified_notification_presentation.dart';
import '../domain/notification_mute_state.dart';
import 'notification_message_hint.dart';

/// Notification-owned projection workflow over narrow injected local ports.
class VerifiedNotificationProjection {
  const VerifiedNotificationProjection({
    required this.check,
    required this.readMessage,
    required this.contactName,
    required this.profileName,
    required this.isBlocked,
    required this.readMute,
    required this.readPreview,
    this.target,
    this.localPeerId,
    this.diagnostic,
  });
  final void Function() check;
  final Future<({Message message, Chat? chat})?> Function() readMessage;
  final Future<String?> Function(String) contactName;
  final Future<String?> Function(String) profileName;
  final Future<bool> Function(String) isBlocked;
  final Future<NotificationMuteState> Function() readMute;
  final Future<bool> Function() readPreview;
  final NotificationMessageHint? target;
  final String? localPeerId;
  final DiagnosticContext? diagnostic;

  InboundNotification? _reject(
    DiagnosticCheckpoint checkpoint,
    DiagnosticReason reason,
  ) {
    diagnostic?.event(
      DiagnosticEventCode.notificationPresentation,
      DiagnosticComponent.nse,
      DiagnosticStage.validation,
      DiagnosticResult.deferred,
      checkpoint: checkpoint,
      reason: reason,
    );
    return null;
  }

  /// Called only after handle/finish commit. Reliable's ledger first-writer
  /// claim and ACK precede the delivery sink. An exact APNs target may read an
  /// already claimed unread message to replace this OS request's placeholder;
  /// it does not redeliver Chat or emit another application notification.
  Future<InboundNotification?> project() async {
    check();
    final committed = await readMessage();
    // The Chat reader distinguishes missing ledger/message/deleted group.
    if (committed == null) return null;
    final message = committed.message;
    final chat = committed.chat;
    final group = chat?.isGroup == true;
    final sender = message.senderPeerId ?? (group ? '' : message.peerId);
    final hint = target;
    if (hint != null) {
      if (localPeerId == null || hint.senderPeerId == localPeerId) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetIdentity,
          DiagnosticReason.invalidConfiguration,
        );
      }
      if (!hint.group && hint.recipientPeerId != localPeerId) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetRecipient,
          DiagnosticReason.inboundScopeMismatch,
        );
      }
      if (hint.group != group ||
          message.id != hint.messageId ||
          message.peerId != hint.conversationId) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetScope,
          DiagnosticReason.inboundScopeMismatch,
        );
      }
      if (sender != hint.senderPeerId) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetSender,
          DiagnosticReason.authenticationFailure,
        );
      }
      if (!message.incoming) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetDirection,
          DiagnosticReason.permissionDenied,
        );
      }
      if (message.isRead) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetUnread,
          DiagnosticReason.permissionDenied,
        );
      }
      if (group && !chat!.memberPeerIds.contains(localPeerId)) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetMembership,
          DiagnosticReason.permissionDenied,
        );
      }
    }
    if (sender.isEmpty || (group && !chat!.memberPeerIds.contains(sender))) {
      return _reject(
        DiagnosticCheckpoint.notificationTargetMembership,
        DiagnosticReason.permissionDenied,
      );
    }
    final contact = await contactName(sender);
    final profile = await profileName(sender);
    final muted = await readMute();
    final denied = await isBlocked(sender);
    if (denied) {
      return _reject(
        DiagnosticCheckpoint.notificationTargetAccess,
        DiagnosticReason.permissionDenied,
      );
    }
    if (muted.isMuted(
      channel: group
          ? NotificationMuteChannel.groupMessage
          : NotificationMuteChannel.directMessage,
      id: message.peerId,
    )) {
      return _reject(
        DiagnosticCheckpoint.notificationTargetMute,
        DiagnosticReason.permissionDenied,
      );
    }
    final mime = message.mimeType ?? '';
    final kind = message.kind == MessageKind.text
        ? NotificationMessageKind.text
        : mime.startsWith('image/')
        ? NotificationMessageKind.photo
        : mime.startsWith('video/')
        ? NotificationMessageKind.video
        : message.fileName?.startsWith('voice_') == true
        ? NotificationMessageKind.voice
        : mime.startsWith('audio/')
        ? NotificationMessageKind.audio
        : NotificationMessageKind.file;
    if (group) {
      final title = VerifiedNotificationPresentation.sanitize(chat?.name, 80);
      if (title.isEmpty || title == message.peerId) {
        return _reject(
          DiagnosticCheckpoint.notificationTargetTitle,
          DiagnosticReason.notFound,
        );
      }
    }
    final presentation = VerifiedNotificationPresentation.afterDurableCommit(
      authenticated: true,
      durable: true,
      protectedStateAvailable: true,
      migrationComplete: true,
      previewEnabled: await readPreview(),
      blockedOrMuted:
          denied ||
          muted.isMuted(
            channel: group
                ? NotificationMuteChannel.groupMessage
                : NotificationMuteChannel.directMessage,
            id: message.peerId,
          ),
      messageId: message.id,
      senderPeerId: sender,
      conversationId: message.peerId,
      contactName: contact,
      trustedProfileName: profile,
      trustedGroupTitle: group ? chat?.name : null,
      group: group,
      kind: kind,
      verifiedText: message.text,
      // The current blob protocol stores the filename in text, not a caption.
      verifiedCaption:
          message.kind == MessageKind.file && message.text != message.fileName
          ? message.text
          : null,
    );
    check();
    if (presentation == null) {
      return _reject(
        DiagnosticCheckpoint.notificationTargetPresentation,
        DiagnosticReason.invalidConfiguration,
      );
    }
    return InboundNotification(
      verifiedLabel: presentation.title,
      type: message.kind == MessageKind.text
          ? InboundMessageType.text
          : InboundMessageType.media,
      presentation: presentation,
    );
  }
}
