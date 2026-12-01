// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';
import 'durable_badge_composition.dart';
import '../../core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:peerlink/app/badges/app_badge_coordinator.dart';
import 'package:peerlink/features/profile/application/peer_display_name_service.dart';
import 'package:peerlink/features/profile/infrastructure/stored_peer_display_names.dart';
import 'package:peerlink/app/composition/chat_controller_composition.dart';
import 'package:peerlink/app/composition/chat_runtime_node_adapter.dart';
import 'package:peerlink/app/composition/profile_avatar_node_adapter.dart';
import 'package:peerlink/app/composition/settings_controller_composition.dart';
import 'package:peerlink/app/runtime/late_bound_node_ports.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/notification/app_badge_service.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';
import 'package:peerlink/features/invites/application/invite_api.dart';
import 'package:peerlink/features/invites/application/pending_invite_store.dart';
import 'package:peerlink/features/invites/infrastructure/invite_manifest_client.dart';
import 'package:peerlink/features/invites/infrastructure/storage_pending_invite_store.dart';
import 'package:peerlink/features/profile/application/avatar_service.dart';
import 'package:peerlink/features/profile/infrastructure/local_avatar_cache.dart';
import 'package:peerlink/features/profile/application/profile_inbound_service.dart';
import 'package:peerlink/features/profile/application/profile_metadata_service.dart';
import 'package:peerlink/features/profile/application/peer_profile_read_model.dart';
import 'package:peerlink/features/profile/infrastructure/settings_profile_peer_metadata_store.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';
import 'package:peerlink/features/profile/infrastructure/settings_profile_store.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/moderation/application/moderation_lifecycle_service.dart';
import 'package:peerlink/features/moderation/application/moderation_report_service.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:peerlink/features/moderation/infrastructure/storage_moderation_report_outbox.dart';
import 'package:peerlink/features/notifications/application/notification_mute_preferences.dart';
import 'package:peerlink/features/notifications/infrastructure/settings_notification_mute_preferences.dart';
import 'package:peerlink/core/runtime/self_hosted_deploy_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/ui/state/app_restriction_controller.dart';
import 'package:peerlink/ui/state/calls_controller.dart';
import 'package:peerlink/ui/state/chat_controller.dart';
import 'package:peerlink/ui/state/contacts_controller.dart';
import 'package:peerlink/ui/state/presence_service.dart';
import 'package:peerlink/ui/state/settings_controller.dart';
import 'package:peerlink/ui/state/ui_app_controller.dart';
import 'package:peerlink/ui/performance/ui_performance_telemetry.dart';

class AppUiDependencies {
  AppUiDependencies._({
    required this.appBadgeService,
    required this.badgeCoordinator,
    required this.androidCallNotifications,
    required this.avatarService,
    required this.profileMetadataService,
    required this.peerDisplayNames,
    required this.peerProfileReadService,
    required this.inviteApi,
    required this.pendingInviteStore,
    required this.chatController,
    required this.contactsRepository,
    required this.accessControl,
    required this.callLogRepository,
    required this.callsController,
    required this.contactsController,
    required this.moderationLifecycleService,
    required this.notificationMutePreferences,
    required this.settingsController,
    required this.restrictionController,
    required this.selfHostedDeployService,
    required this.presenceService,
    required this.appController,
    required this.performanceTelemetry,
  });

  factory AppUiDependencies.create({
    required LateBoundIdentityPort identity,
    required LateBoundNetworkPort network,
    required MessagingApi messaging,
    required CallsApi calls,
    required ModerationApi moderation,
    required RuntimeEventsApi events,
    required StorageService storage,
  }) {
    const chatSummaryStore = ChatDatabaseSummaryStore();
    final appBadgeService = AppBadgeService(
      storage: storage,
      loadUnreadMessagesCount: chatSummaryStore.unreadMessagesCount,
    );
    final peerDisplayNames = StoredPeerDisplayNames.create(storage);
    final contactsRepository = ContactsRepository(
      storage: storage,
      displayNames: peerDisplayNames,
    );
    final accessControl = PeerAccessControlService(
      settingsBox: storage.getSettings(),
      contactsRepository: contactsRepository,
    );
    final moderationReports = ModerationReportService(
      settingsBox: storage.getSettings(),
      outbox: StorageModerationReportOutbox(storage.getSettings()),
      localPeerId: () => identity.peerId,
      deliverReport: moderation.submitModerationReport,
    );
    final moderationLifecycleService = ModerationLifecycleService(
      reports: moderationReports,
      log: (message) => developer.log(message, name: 'moderation'),
    );
    final notificationMutePreferences = SettingsNotificationMutePreferences(
      settings: storage.getSettings(),
      onChanged: () => network.syncAccessPolicyIfBound(
        reason: 'notification_mute_changed',
        force: true,
      ),
    );
    final callLogRepository = CallLogRepository(storage: storage);
    final callsController = CallsController(repository: callLogRepository);
    final contactsController = ContactsController(
      repository: contactsRepository,
      accessControl: accessControl,
      onAccessPolicyChanged: (reason) =>
          unawaited(network.syncDeviceStateIfBound(reason)),
      onAccessPolicyChangedNow: network.syncDeviceStateIfBound,
    );
    contactsController.loadIntoMemory();
    final avatarService = AvatarService(
      bootstrapSync: false,
      restoreCachedAvatar: LocalAvatarCache(
        storage: storage,
      ).restorePathForPeer,
      transport: ProfileAvatarNodeAdapter.ports(
        identity: identity,
        messaging: messaging,
      ),
      storage: storage,
      chatSummaryStore: chatSummaryStore,
      contacts: contactsController,
    );
    final profileMetadataService = ProfileMetadataService(
      serializeIncoming: storage.getSettings().withMutationLock,
      readIncomingState: SettingsPeerProfileStore(
        storage: storage,
      ).readIncomingState,
      store: SettingsProfileStore(storage: storage),
      peerMetadataStore: SettingsProfilePeerMetadataStore(storage: storage),
      peerProfiles: SettingsPeerProfileStore(storage: storage),
      transport: ProfileAvatarNodeAdapter.ports(
        identity: identity,
        messaging: messaging,
      ),
      contacts: contactsController,
    );
    peerDisplayNames.bindUpdates([
      contactsController.nameUpdatesStream,
      profileMetadataService.updatesStream,
    ]);
    final peerProfileReadService = PeerProfileReadService(
      displayNames: contactsRepository.displayNames,
      profiles: profileMetadataService,
      updatesStream: contactsRepository.displayNames.updatesStream,
      contacts: contactsController,
      accessPolicy: accessControl,
      localProfile: profileMetadataService,
      localPeerId: identity.peerId,
    );
    final inviteApi = InviteManifestClient();
    final pendingInviteStore = StoragePendingInviteStore(storage);
    final settingsController = SettingsController(
      identity: identity,
      network: network,
      messaging: messaging,
      storage: storage,
      profileMetadata: profileMetadataService,
      displayNames: peerDisplayNames,
      dependenciesFactory: SettingsControllerComposition.create,
      isNetworkReady: () => network.isBound,
    );
    final badgeCoordinator = AppBadgeCoordinator(
      loadDurableSnapshot: Platform.isIOS
          ? () => DurableBadgeComposition.read(
              storage: storage,
              diagnostic: AppFileLogger.context,
              check: () {},
            )
          : null,
      appBadgeService: appBadgeService,
      callsController: callsController,
      loadDurableUnreadMessagesCount: chatSummaryStore.unreadMessagesCount,
    );
    final chatController = ChatController(
      ChatRuntimeNodeAdapter.ports(
        identity: identity,
        messaging: messaging,
        network: network,
        calls: calls,
        moderation: moderation,
        events: events,
      ),
      storage: storage,
      avatarService: ProfileInboundService(
        avatar: avatarService,
        metadata: profileMetadataService,
      ),
      dependenciesFactory: ChatControllerComposition.create,
      observeAppLifecycle: false,
      isNetworkReady: () => network.isBound,
      onUnreadBadgeCountChanged: (unreadCount) {
        badgeCoordinator.syncAppIconBadge();
      },
    );
    profileMetadataService.bindGroupPeers(
      updates: chatController.messageUpdatesStream.where(
        (peerId) =>
            peerId.isEmpty || chatController.chats[peerId]?.isGroup == true,
      ),
      peerIds: () => chatController.chats.values
          .where(
            (chat) =>
                chat.isGroup && chat.memberPeerIds.contains(identity.peerId),
          )
          .expand((chat) => chat.memberPeerIds),
      networkReady: () => network.isBound,
    );
    final restrictionController = AppRestrictionController(
      identity: identity,
      moderation: moderation,
      calls: calls,
      settingsController: settingsController,
      storage: storage,
    );
    final appController = UiAppController(
      contactsRepository: contactsRepository,
      callLogRepository: callLogRepository,
      contactsController: contactsController,
    );
    return AppUiDependencies._(
      appBadgeService: appBadgeService,
      badgeCoordinator: badgeCoordinator,
      androidCallNotifications: const AndroidCallNotificationService(),
      avatarService: avatarService,
      profileMetadataService: profileMetadataService,
      peerDisplayNames: peerDisplayNames,
      peerProfileReadService: peerProfileReadService,
      inviteApi: inviteApi,
      pendingInviteStore: pendingInviteStore,
      chatController: chatController,
      contactsRepository: contactsRepository,
      accessControl: accessControl,
      callLogRepository: callLogRepository,
      callsController: callsController,
      contactsController: contactsController,
      moderationLifecycleService: moderationLifecycleService,
      notificationMutePreferences: notificationMutePreferences,
      settingsController: settingsController,
      restrictionController: restrictionController,
      selfHostedDeployService: SelfHostedDeployService(),
      presenceService: PresenceService(presence: network),
      appController: appController,
      performanceTelemetry: UiPerformanceTelemetry(),
    );
  }

  final AppBadgeService appBadgeService;
  final AppBadgeCoordinator badgeCoordinator;
  final AndroidCallNotificationService androidCallNotifications;
  Stream<(String, String)> get androidCallDeclines =>
      androidCallNotifications.declines;
  final AvatarService avatarService;
  final ProfileMetadataService profileMetadataService;
  final PeerDisplayNameService peerDisplayNames;
  final PeerProfileReadService peerProfileReadService;
  final InviteApi inviteApi;
  final PendingInviteStore pendingInviteStore;
  final ChatController chatController;
  final ContactsRepository contactsRepository;
  final PeerAccessControlService accessControl;
  final CallLogRepository callLogRepository;
  final CallsController callsController;
  final ContactsController contactsController;
  final ModerationLifecycleService moderationLifecycleService;
  final NotificationMutePreferences notificationMutePreferences;
  final SettingsController settingsController;
  final AppRestrictionController restrictionController;
  final SelfHostedDeployService selfHostedDeployService;
  final PresenceService presenceService;
  final UiAppController appController;
  final UiPerformanceTelemetry performanceTelemetry;

  Future<void> dispose() async {
    await badgeCoordinator.dispose();
    await peerDisplayNames.dispose();
    contactsController.dispose();
    settingsController.dispose();
    await profileMetadataService.dispose();
    await chatController.dispose();
    await moderationLifecycleService.dispose();
    await avatarService.dispose();
    await presenceService.dispose();
    performanceTelemetry.dispose();
  }
}
