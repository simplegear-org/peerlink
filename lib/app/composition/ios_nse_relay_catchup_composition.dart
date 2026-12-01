// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'durable_badge_composition.dart';
import '../../core/messaging/chat_service.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../../core/messaging/inbound_execution.dart';
import '../../core/messaging/bounded_inbound_pipeline.dart';
import '../../core/messaging/reliable_messaging_service.dart';
import '../../core/platform/shared_storage_access.dart';
import '../../core/relay/http_relay_client.dart';
import '../../core/relay/relay_media_transfer_service.dart';
import '../../core/runtime/sqlite_reliable_delivery_ledger.dart';
import '../../core/security/account_identity.dart';
import '../../features/chat/application/chat_inbound_ports.dart';
import '../../features/moderation/application/peer_access_control_service.dart';
import '../../features/notifications/infrastructure/settings_notification_mute_preferences.dart';
import '../../features/notifications/infrastructure/settings_notification_preview_preferences.dart';
import '../../features/profile/application/profile_inbound_handler.dart';
import '../../features/profile/application/profile_inbound_service.dart';
import '../../features/profile/application/bounded_profile_metadata_inbound_handler.dart';
import '../../features/profile/infrastructure/settings_peer_profile_store.dart';
import '../../features/contacts/infrastructure/contacts_repository.dart';
import '../../core/runtime/server_endpoint_normalizer.dart';
import 'chat_inbound_application_composition.dart';
import 'shared_storage_composition.dart';
import '../../features/notifications/application/notification_message_hint.dart';

/// Composition only. Native bootstrap must select an explicitly gated root;
/// neither APNs fields nor a configuration file can authorize this capability.
class IosNseRelayCatchupComposition {
  const IosNseRelayCatchupComposition._();

  static const settingsKeys = [
    'relay_servers',
    PeerAccessControlService.allowMessagesOnlyFromContactsKey,
    PeerAccessControlService.blockedPeersKey,
    SettingsNotificationMutePreferences.storageKey,
    SettingsNotificationPreviewPreferences.storageKey,
    RelayMediaRetryCoordinator.stateKey,
  ];

  /// Includes protected admission, all admitted work, disposal and lease release.
  /// The deadline is created BEFORE storage bootstrap, never renewed per stage.
  static Future<InboundRunResult> withSharedStorage({
    required SharedStorageAccess access,
    required InboundExecution execution,
    required InboundNotificationSink notify,
    bool restoreAttachments = true,
    Future<Directory> Function()? prepareMediaTemporary,
    NotificationMessageHint? notificationTarget,
    void Function(int)? onBadge,
  }) => execution.diagnostic.trace(
    DiagnosticEventCode.nseCatchup,
    DiagnosticComponent.nse,
    DiagnosticStage.operation,
    () async {
      try {
        execution.check();
        return await SharedStorageComposition.withInbound(
          access: access,
          settingsKeys: settingsKeys,
          media: execution.limits.maxBlobBytes > 0,
          checkAdmission: () => execution.check(),
          prepareMediaTemporary: prepareMediaTemporary,
          run: (scope) {
            execution.diagnostic.event(
              DiagnosticEventCode.nseStorageReady,
              DiagnosticComponent.nse,
              DiagnosticStage.admission,
              DiagnosticResult.success,
            );
            execution.diagnostic.event(
              DiagnosticEventCode.storageAdmission,
              DiagnosticComponent.storage,
              DiagnosticStage.admission,
              DiagnosticResult.success,
            );
            return execution.diagnostic.trace(
              DiagnosticEventCode.nseRelayStarted,
              DiagnosticComponent.nse,
              DiagnosticStage.dispatch,
              () async {
                final result = await run(
                  scope: scope,
                  execution: execution,
                  notify: notify,
                  restoreAttachments: restoreAttachments,
                  notificationTarget: notificationTarget,
                  onBadge: onBadge,
                );
                execution.diagnostic.event(
                  DiagnosticEventCode.nseRelayCompleted,
                  DiagnosticComponent.nse,
                  DiagnosticStage.completion,
                  inboundStatusResult(result.status),
                  reason: inboundStatusReason(result.status),
                );
                return result;
              },
              outcome: (result) => inboundStatusResult(result.status),
              reason: (result) => inboundStatusReason(result.status),
            );
          },
        );
      } on InboundStopped catch (stopped) {
        return InboundRunResult(stopped.status);
      } on SharedProtectedStateUnavailable {
        execution.diagnose(InboundDiagnostic.keychainUnavailable);
        return const InboundRunResult(InboundRunStatus.storageUnavailable);
      } catch (_) {
        execution.diagnose(InboundDiagnostic.storageUnavailable);
        // Admission failure contains no paths, Keychain errors or secret values.
        return const InboundRunResult(InboundRunStatus.storageUnavailable);
      }
    },
    outcome: (result) => inboundStatusResult(result.status),
    reason: (result) => inboundStatusReason(result.status),
  );

  /// Also usable by disposable host fixtures with the same admitted capabilities.
  /// No initialize(): foreground outbox, prekey and polling work must not start.
  static Future<InboundRunResult> run({
    required SharedInboundStorage scope,
    required InboundExecution execution,
    required InboundNotificationSink notify,
    HttpRelayClient? relayClient,
    bool restoreAttachments = true,
    NotificationMessageHint? notificationTarget,
    void Function(int)? onBadge,
  }) => execution.diagnostic.trace(
    DiagnosticEventCode.nseRun,
    DiagnosticComponent.nse,
    DiagnosticStage.operation,
    () async {
      try {
        execution.check();
      } on InboundStopped catch (stopped) {
        return InboundRunResult(stopped.status);
      }
      final raw = scope.storage.getSettings().get('relay_servers');
      if (raw != null && raw is! List) {
        return const InboundRunResult(InboundRunStatus.fatalConfigurationError);
      }
      final endpoints = (raw as List? ?? const [])
          .map(
            (value) =>
                ServerEndpointNormalizer.normalizeRelay(value.toString()),
          )
          .where((value) => value.isNotEmpty)
          .toSet()
          .toList(growable: false);
      final relay = relayClient ?? HttpRelayClient(servers: endpoints);
      final messaging = ReliableMessagingService(
        relay,
        scope.sessions,
        scope.identity.nodeId,
        stateBox: scope.storage.getSettings(),
        deliveryLedger: SqliteReliableDeliveryLedger(),
      )..configureRelayServers(endpoints, startBackgroundWork: false);
      ChatInboundApplicationDependencies? chat;
      BoundedInboundPipeline? pipeline;
      try {
        final deferred = _DeferredNseControls(scope.identity.nodeId, execution);
        chat = ChatInboundApplicationComposition.create(
          storage: scope.storage,
          runtime: deferred,
          account: deferred,
          profile: ProfileInboundService(
            avatar: deferred,
            metadata: BoundedProfileMetadataInboundHandler(
              execution: execution,
              commit: (peer, update) =>
                  SettingsPeerProfileStore(
                    storage: scope.storage,
                  ).commitBoundedUsername(
                    peer,
                    update,
                    check: execution.check,
                    applyContact: (name) =>
                        ContactsRepository(
                          storage: scope.storage,
                        ).applyBoundedRemoteUsername(
                          peerId: peer,
                          username: name,
                          check: execution.check,
                        ),
                  ),
            ),
          ),
          execution: execution,
          boundedBlobDownload: execution.limits.maxBlobBytes > 0 ? relay : null,
          restoreAttachments: restoreAttachments,
          decryptDirectBytes: messaging.decryptFromPeerBounded,
        );
        final owner = chat;
        pipeline = messaging.createBoundedInbound(
          priorityEnvelopeId: notificationTarget?.messageId,
          persist: (envelope, context) async {
            context.check();
            await owner.service.handle(
              ChatMessage.fromReliableEnvelope(envelope),
            );
            context.check();
            if (notificationTarget != null) return null;
            try {
              return await owner.verifiedNotificationProjection();
            } catch (_) {
              // Formatting cannot undo Chat admission. Keep original OS content.
              context.check();
              return null;
            }
          },
          notify: notify,
          drainMedia: owner.drainMedia,
        );
        final result = await pipeline.run(execution);
        var outcome = result;
        // A network failure cannot invalidate an already committed local target.
        // Retain the network result; projection still requires the exact ledger,
        // Chat row and current policy, within the original live execution.
        if (notificationTarget != null &&
            const {
              InboundRunStatus.completed,
              InboundRunStatus.retryRequired,
              InboundRunStatus.partial,
              InboundRunStatus.networkUnavailable,
            }.contains(result.status)) {
          final projection = await execution.wait(
            () => execution.diagnostic.trace(
              DiagnosticEventCode.notificationPresentation,
              DiagnosticComponent.nse,
              DiagnosticStage.read,
              () => owner.verifiedNotificationProjection(
                target: notificationTarget,
                localPeerId: scope.identity.nodeId,
              ),
              checkpoint: DiagnosticCheckpoint.notificationTargetRead,
              outcome: (value) => value == null
                  ? DiagnosticResult.deferred
                  : DiagnosticResult.success,
              reason: (value) => value == null
                  ? DiagnosticReason.notificationTargetUnavailable
                  : DiagnosticReason.none,
            ),
          );
          if (projection == null &&
              result.status != InboundRunStatus.networkUnavailable) {
            outcome = InboundRunResult(
              InboundRunStatus.retryRequired,
              handled: result.handled,
              bytes: result.bytes,
            );
          } else if (projection != null) {
            await execution.wait(() => notify(projection));
          }
        }
        // Read last: duplicate/already-read targets can have no text projection.
        // A deferred old envelope does not invalidate committed Chat/Calls state.
        // Use the same active-lifetime eligibility as exact text projection.
        if (onBadge != null &&
            const {
              InboundRunStatus.completed,
              InboundRunStatus.retryRequired,
              InboundRunStatus.partial,
              InboundRunStatus.networkUnavailable,
            }.contains(result.status)) {
          // A batch can report retry after a terminal execution stop. Optional
          // badge work must neither restart it nor replace its existing result.
          try {
            execution.check();
          } on InboundStopped {
            return outcome;
          }
          try {
            final snapshot = await execution.wait(
              () => DurableBadgeComposition.read(
                storage: scope.storage,
                diagnostic: execution.diagnostic,
                check: execution.check,
              ),
            );
            execution.check();
            onBadge(snapshot.total);
          } on InboundStopped {
            rethrow;
          } catch (_) {
            // Optional badge failure must not undo delivery or verified text.
            execution.check();
          }
        }
        return outcome;
      } finally {
        // A timed-out SQL/crypto future still owns its resources until it settles.
        try {
          await pipeline?.waitForIdle();
        } finally {
          try {
            await messaging.dispose();
          } finally {
            chat?.dispose();
          }
        }
      }
    },
    outcome: (result) => inboundStatusResult(result.status),
    reason: (result) => inboundStatusReason(result.status),
  );
}

/// Unsupported controls stay on Relay for foreground recovery, without ACK.
/// The existing bounded admission permits only local durable effects. This port
/// is defense in depth against dispatch adding an external effect accidentally.
class _DeferredNseControls
    implements GroupFlowRuntimePort, InboundAccountPort, ProfileInboundHandler {
  _DeferredNseControls(this.peerId, this.execution);
  @override
  final String peerId;
  final InboundExecution execution;

  @override
  Future<AccountIdentity> applyAccountMembershipUpdate({
    required AccountIdentity incoming,
    required String actorDeviceId,
    required String action,
    required Iterable<String> affectedDeviceIds,
    required int updatedAtMs,
    required String signature,
  }) async => _defer();

  Never _defer() {
    execution.check();
    throw const InboundStopped(InboundRunStatus.retryRequired);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => _defer();
}
