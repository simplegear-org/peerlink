// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/features/profile/domain/peer_display_name.dart';

enum NotificationMessageKind { text, photo, video, voice, audio, file }

/// Ephemeral authenticated Chat projection. Never serialize to push, logs or
/// an unencrypted cache. Only the durable inbound owner may supply its input.
class VerifiedNotificationPresentation {
  const VerifiedNotificationPresentation._({
    required this.stableNotificationId,
    required this.title,
    required this.body,
    required this.previewEnabled,
  });

  final String stableNotificationId;
  final String title;
  final String body;
  final bool previewEnabled;

  /// Inputs are local authenticated data, never APNs/FCM display fields.
  static VerifiedNotificationPresentation? afterDurableCommit({
    required bool authenticated,
    required bool durable,
    required bool protectedStateAvailable,
    required bool migrationComplete,
    required bool previewEnabled,
    required bool blockedOrMuted,
    required String messageId,
    required String senderPeerId,
    required String conversationId,
    String? contactName,
    String? trustedProfileName,
    String? trustedGroupTitle,
    bool group = false,
    NotificationMessageKind kind = NotificationMessageKind.text,
    String? verifiedText,
    String? verifiedCaption,
  }) {
    if (!authenticated ||
        !durable ||
        !protectedStateAvailable ||
        !migrationComplete ||
        blockedOrMuted ||
        messageId.isEmpty ||
        senderPeerId.isEmpty ||
        senderPeerId.length > 512 ||
        conversationId.isEmpty ||
        conversationId.length > 512 ||
        messageId.length > 512) {
      return null;
    }
    final sender = resolveSender(senderPeerId, contactName, trustedProfileName);
    final groupTitle = sanitize(trustedGroupTitle, 80);
    // Unknown group authority must not publish a participant or plaintext.
    if (group && (groupTitle.isEmpty || groupTitle == conversationId)) {
      return null;
    }
    final label = switch (kind) {
      NotificationMessageKind.text => 'Сообщение',
      NotificationMessageKind.photo => 'Фото',
      NotificationMessageKind.video => 'Видео',
      NotificationMessageKind.voice => 'Голосовое сообщение',
      NotificationMessageKind.audio => 'Аудио',
      NotificationMessageKind.file => 'Файл',
    };
    final text = previewEnabled
        ? sanitize(
            kind == NotificationMessageKind.text
                ? verifiedText
                : verifiedCaption,
            240,
          )
        : '';
    final detail = text.isEmpty
        ? label
        : kind == NotificationMessageKind.text
        ? text
        : '$label: $text';
    return VerifiedNotificationPresentation._(
      // Length framing avoids ambiguous concatenation of arbitrary protocol IDs.
      stableNotificationId:
          '${conversationId.length}:$conversationId$messageId',
      title: group ? groupTitle : sender,
      body: group ? '$sender: $detail' : detail,
      previewEnabled: previewEnabled,
    );
  }

  static String resolveSender(String peerId, String? contact, String? profile) {
    // PeerID fallback is complete: reject unsafe IDs instead of truncating them.
    final clean = sanitize(peerId, 512);
    return PeerDisplayName.resolve(
      peerId: clean == peerId && clean.isNotEmpty ? peerId : 'PeerLink',
      contactName: contact?.trim() == peerId ? null : sanitize(contact, 80),
      profileName: profile?.trim() == peerId ? null : sanitize(profile, 80),
      compact: false,
    );
  }

  /// Single-line bounded output; strips bidi overrides/isolates, controls,
  /// zero-width layout controls and Unicode line/paragraph separators.
  /// Homoglyphs are not identity evidence; trust always remains bound to PeerID.
  static String sanitize(String? raw, int limit) {
    if (raw == null) return '';
    final output = <int>[];
    for (final rune in raw.runes.take(4096)) {
      if (rune < 32 ||
          (rune >= 0x7f && rune <= 0x9f) ||
          rune == 0x061c ||
          (rune >= 0x200b && rune <= 0x200f) ||
          (rune >= 0x2028 && rune <= 0x202e) ||
          (rune >= 0x2060 && rune <= 0x206f) ||
          rune == 0xfeff ||
          (rune >= 0xd800 && rune <= 0xdfff)) {
        continue;
      }
      output.add(rune);
      if (output.length >= limit) break;
    }
    return String.fromCharCodes(output).trim();
  }
}
