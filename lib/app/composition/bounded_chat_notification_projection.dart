// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/features/chat/infrastructure/chat_inbound_state_adapter.dart';
import 'package:peerlink/features/notifications/application/verified_notification_projection.dart';
import 'package:peerlink/features/notifications/infrastructure/settings_notification_mute_preferences.dart';
import 'package:peerlink/features/notifications/infrastructure/settings_notification_preview_preferences.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';
import 'package:peerlink/features/notifications/application/notification_message_hint.dart';

class BoundedChatNotificationProjection {
  static VerifiedNotificationProjection create(
    ChatInboundStateAdapter state, {
    NotificationMessageHint? target,
    String? localPeerId,
  }) => VerifiedNotificationProjection(
    check: state.checkNotificationExecution,
    readMessage: target == null
        ? state.readCommittedNotificationMessage
        : () => state.readCommittedNotificationTarget(
            peerId: target.conversationId,
            messageId: target.messageId,
            group: target.group,
          ),
    target: target,
    localPeerId: localPeerId,
    diagnostic: state.execution?.diagnostic,
    contactName: ContactsRepository(
      storage: state.storage,
    ).readBoundedDisplayName,
    profileName: SettingsPeerProfileStore(
      storage: state.storage,
    ).readBoundedDisplayName,
    isBlocked: target == null
        ? PeerAccessControlService.forStorage(
            state.storage,
          ).isBlockedPersistedBounded
        : (peer) => PeerAccessControlService.forStorage(
            state.storage,
          ).isIncomingNotificationDeniedBounded(peer, group: target.group),
    readMute: () => SettingsNotificationMutePreferences.readBoundedState(
      state.storage.getSettings(),
    ),
    readPreview: SettingsNotificationPreviewPreferences(
      state.storage.getSettings(),
    ).readEnabled,
  );
}
