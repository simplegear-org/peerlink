// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io' show Platform;
import 'package:peerlink/features/chat/application/group_transport_admission.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';

import 'package:peerlink/core/runtime/server_endpoint_normalizer.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/app/composition/chat_inbound_application_composition.dart';
import 'package:peerlink/app/background/headless_inbound_runtime_adapter.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_client.dart';
import 'package:peerlink/core/relay/storage_peer_relay_directory.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/sqlite_reliable_delivery_ledger.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_application_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/push_servers_service.dart';
import 'package:peerlink/core/push/push_api_client.dart';
import 'package:peerlink/core/push/push_event_service.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/profile/application/avatar_service.dart';
import 'package:peerlink/features/profile/infrastructure/local_avatar_cache.dart';
import 'package:peerlink/features/profile/application/profile_inbound_service.dart';
import 'package:peerlink/features/profile/application/profile_metadata_service.dart';
import 'package:peerlink/features/profile/infrastructure/settings_profile_store.dart';
import 'package:peerlink/features/profile/infrastructure/settings_profile_peer_metadata_store.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';
import 'package:peerlink/features/calls/application/call_notification_decline_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/calls/infrastructure/relay_call_notification_control_sender.dart';

/// Minimal isolate-local runtime for a background message wake-up.
///
/// Its reliable callback is bound directly to the application inbound owner;
/// it intentionally has no foreground runtime, node or presentation graph.
class HeadlessMessageRuntime {
  HeadlessMessageRuntime._({
    required this.storage,
    required this.messaging,
    required this.inboundApplicationService,
    required this.backgroundMessageSync,
    required AvatarService avatar,
    required ProfileMetadataService profile,
    required this.inboundDependencies,
  }) : _avatar = avatar,
       _profile = profile;
  final AvatarService _avatar;
  final ProfileMetadataService _profile;
  final ChatInboundApplicationDependencies inboundDependencies;

  final StorageService storage;
  final ReliableMessagingService messaging;
  final ChatInboundApplicationService inboundApplicationService;
  final BackgroundMessageSyncCoordinator backgroundMessageSync;
  Future<void>? _disposeFuture;
  bool _disposed = false;

  bool get isDisposed => _disposed;

  static Future<HeadlessMessageRuntime> create({
    required StorageService storage,
    IdentityService? identityService,
    RelayClient? relay,
    ChatSummaryStore summaryStore = const ChatDatabaseSummaryStore(),
  }) async {
    await storage.initLightweight();
    final identity =
        identityService ??
        IdentityService(
          keyStore: SecureIdentityKeyStore(secrets: storage.secretStore),
        );
    await identity.initialize();
    final sessions = SessionManager(
      peerIdentityStore: SecurePeerIdentityStore(secrets: storage.secretStore),
      identity: identity,
      crypto: SessionCrypto(),
      signatures: SignatureService(),
    );
    final relayClient = relay ?? HttpRelayClient(servers: const <String>[]);
    final messaging = ReliableMessagingService(
      relayClient,
      sessions,
      identity.nodeId,
      enableEncryption: true,
      allowAutomaticWork: false,
      groupTransportAdmission: GroupTransportAdmission(
        storage.getGroupKeys(),
        ChatOutboundCodec(localPeerIdProvider: () => identity.nodeId),
        storage.getGroupMeta().readBoundedPath,
        identity.nodeId,
      ).allows,
      stateBox: storage.getSettings(),
      deliveryLedger: SqliteReliableDeliveryLedger(),
      peerRelayDirectory: StoragePeerRelayDirectory(
        settings: storage.getSettings(),
      ),
    );
    AvatarService? avatar;
    ProfileMetadataService? createdProfile;
    ChatInboundApplicationDependencies? createdApplication;
    try {
      await messaging.initialize();
      final relayServers =
          (storage.getSettings().get('relay_servers') as List? ??
                  const <dynamic>[])
              .map(
                (value) =>
                    ServerEndpointNormalizer.normalizeRelay(value.toString()),
              )
              .where((value) => value.isNotEmpty)
              .toList(growable: false);
      messaging.configureRelayServers(relayServers);

      if (Platform.isAndroid) {
        final declineSender = RelayCallNotificationControlSender(
          messaging: messaging,
          ownsMessaging: false,
        );
        final declineRecovery = await CallNotificationDeclineService(
          repository: CallLogRepository(storage: storage),
          sendControl: ({required peerId, required callId, required text}) =>
              declineSender.send(peerId: peerId, callId: callId, text: text),
        ).recoverPending();
        if (declineRecovery.attempted > 0) {
          AppFileLogger.log(
            '[call_notification] headless durable recovery '
            'attempted=${declineRecovery.attempted} '
            'completed=${declineRecovery.completed} '
            'failed=${declineRecovery.failed}',
          );
        }
      }

      final runtime = HeadlessInboundRuntimeAdapter(
        identity: identity,
        messaging: messaging,
        pushEvents: PushEventService(
          identity: identity,
          pushApiClient: PushApiClient(),
          resolvePushBaseUris: () =>
              PushServersService.extractActiveEndpointsFromStorage(
                storage.getSettings().get('push_servers') as List? ?? const [],
              ).map(Uri.parse).toList(),
          pushBearerToken: () =>
              const String.fromEnvironment('PEERLINK_PUSH_API_TOKEN'),
          log: (_) => AppFileLogger.log(
            '[headless_control] silent push delivery outcome',
          ),
        ),
      );
      messaging.setAcceptedGroupKeyControlHandler(
        runtime.sendAcceptedGroupKeyControlWake,
      );
      final contacts = ContactsRepository(storage: storage);
      avatar = AvatarService(
        restoreCachedAvatar: LocalAvatarCache(
          storage: storage,
        ).restorePathForPeer,
        transport: runtime,
        storage: storage,
        chatSummaryStore: const ChatDatabaseSummaryStore(),
        contacts: contacts,
        bootstrapSync: false,
      );
      final profile = ProfileMetadataService(
        serializeIncoming: storage.getSettings().withMutationLock,
        readIncomingState: SettingsPeerProfileStore(
          storage: storage,
        ).readIncomingState,
        store: SettingsProfileStore(storage: storage),
        peerMetadataStore: SettingsProfilePeerMetadataStore(storage: storage),
        peerProfiles: SettingsPeerProfileStore(storage: storage),
        transport: runtime,
        contacts: contacts,
      );
      createdProfile = profile;
      final application = ChatInboundApplicationComposition.create(
        storage: storage,
        runtime: runtime,
        account: runtime,
        profile: ProfileInboundService(avatar: avatar, metadata: profile),
        summaryStore: summaryStore,
      );
      createdApplication = application;
      await application.state.initialize();
      messaging.setIncomingHandler((envelope) async {
        await application.service.handle(
          HeadlessInboundRuntimeAdapter.toChatMessage(envelope),
        );
        return true;
      });
      return HeadlessMessageRuntime._(
        storage: storage,
        messaging: messaging,
        inboundApplicationService: application.service,
        avatar: avatar,
        profile: profile,
        inboundDependencies: application,
        backgroundMessageSync: BackgroundMessageSyncCoordinator(
          pollRelay: messaging.pollRelay,
          pollRelayForWake: ({relayServers, required deadline}) async {
            final fetched = await messaging.pollRelayForWake(
              relayServers: relayServers,
              deadline: deadline,
            );
            await application.groups.drainAcknowledgements(deadline);
            return fetched;
          },
        ),
      );
    } catch (_) {
      createdApplication?.dispose();
      await avatar?.dispose();
      await createdProfile?.dispose();
      await messaging.dispose();
      rethrow;
    }
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    await backgroundMessageSync.dispose();
    _disposed = true;
    messaging.setIncomingHandler(null);
    await messaging.dispose();
    await _avatar.dispose();
    await _profile.dispose();
    inboundDependencies.dispose();
  }
}
