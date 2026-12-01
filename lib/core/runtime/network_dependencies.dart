// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:typed_data';
import 'dart:io' show Platform;

import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';

import 'storage_service.dart';
import '../security/identity_service.dart';
import '../security/session_crypto.dart';
import '../security/signature_service.dart';
import '../security/session_manager.dart';
import '../calls/call_service.dart';
import 'package:peerlink/features/calls/platform/platform_call_proximity_port.dart';
import '../notification/app_badge_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/calls/application/call_notification_decline_service.dart';
import 'package:peerlink/features/calls/infrastructure/relay_call_notification_control_sender.dart';
import '../transport/transport_manager.dart';
import '../overlay/overlay_router.dart';
import '../messaging/reliable_messaging_service.dart';
import '../messaging/chat_service.dart';
import '../dht/routing_table.dart';
import '../dht/record_store.dart';
import '../dht/rpc/kademlia_protocol.dart';
import '../dht/dht_transport.dart';
import '../node/mesh_node.dart';
import '../node/mesh_node_runtime_adapters.dart';
import '../node/node_facade.dart';
import '../node/reliable_call_control_adapter.dart';
import '../push/push_api_client.dart';
import '../relay/http_relay_client.dart';
import '../relay/storage_peer_relay_directory.dart';
import '../signaling/bootstrap_signaling_models.dart';
import '../signaling/multi_bootstrap_signaling_service.dart';
import '../turn/turn_allocator.dart';
import 'server_health_coordinator.dart';
import 'server_availability_service.dart';
import 'infrastructure_routing_service.dart';
import 'main_isolate_stall_diagnostics.dart';
import 'network_event_bus.dart';
import 'push_token_service.dart';
import 'contacts_repository.dart';
import 'peer_access_control_service.dart';
import 'runtime_servers_merge_orchestrator.dart';
import 'sqlite_reliable_delivery_ledger.dart';
import 'package:peerlink/features/chat/application/group_transport_admission.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';

/// Сборка и wiring всех сетевых зависимостей приложения.
enum NetworkInitializationStage { storage, identity, turn, messaging, node }

class NetworkDependencies {
  final int instanceId = identityHashCode(Object());
  late final NetworkEventBus eventBus;
  late final MeshNode node;
  late final NodeFacade nodeFacade;
  late final StorageService storage;
  MeshNode? _ownedNode;
  ServerHealthCoordinator? _health;
  CallNotificationDeclineService? _callNotificationDeclineRecovery;
  Future<void>? _disposeFuture;

  NetworkDependencies._();

  /// Фабричный метод создания и инициализации dependency graph.
  static Future<NetworkDependencies> create({
    required StorageService storage,
    IdentityService? identity,
    ServerHealthCoordinator? serverHealth,
    void Function(NetworkInitializationStage)? onInitializationStage,
    void Function(IdentityInitializationStage)? onIdentityInitializationStage,
  }) async {
    final deps = NetworkDependencies._();
    deps.storage = storage;
    AppFileLogger.log('[network] create:new instance=${deps.instanceId}');
    try {
      await MainIsolateStallDiagnostics.measure(
        'network_runtime_create_start',
        () => deps._initialize(
          onInitializationStage,
          onIdentityInitializationStage,
          identity,
          serverHealth,
        ),
      );
    } catch (_) {
      await deps.dispose();
      rethrow;
    }
    return deps;
  }

  /// Инициализирует core-сервисы и связывает их в единый runtime.
  Future<void> _initialize(
    void Function(NetworkInitializationStage)? onInitializationStage,
    void Function(IdentityInitializationStage)? onIdentityInitializationStage,
    IdentityService? localIdentity,
    ServerHealthCoordinator? localHealth,
  ) async {
    try {
      AppFileLogger.log('[network] initialize:start instance=$instanceId');
      StartupDiagnostics.mark(
        'network_runtime:start',
        engineRole: 'foreground',
      );
      eventBus = NetworkEventBus();
      AppFileLogger.log('[network] eventBus:ready');
      onInitializationStage?.call(NetworkInitializationStage.storage);
      await storage.init();

      // ============================
      // CORE SERVICES
      // ============================

      AppFileLogger.log('[network] creating IdentityService');
      final identity =
          localIdentity ??
          IdentityService(
            keyStore: SecureIdentityKeyStore(secrets: storage.secretStore),
          );
      String? fcmToken;
      try {
        fcmToken = PushTokenService(storage: storage).fcmToken;
      } catch (_) {
        fcmToken = null;
      }
      AppFileLogger.log('[network] identity:init:start');
      StartupDiagnostics.mark(
        'network_runtime:identity:start',
        engineRole: 'foreground',
      );
      onInitializationStage?.call(NetworkInitializationStage.identity);
      await identity.initialize(
        fcmToken: fcmToken,
        onInitializationStage: (stage) {
          onIdentityInitializationStage?.call(stage);
          switch (stage) {
            case IdentityInitializationStage.agreementPublicKey:
              AppFileLogger.log('identity:keys:ready');
              break;
            case IdentityInitializationStage.installationId:
              AppFileLogger.log('identity:installation:ready');
              break;
            case IdentityInitializationStage.identityBundle:
              AppFileLogger.log('identity:bundle:ready');
              break;
            case IdentityInitializationStage.accountLoadStart:
              AppFileLogger.log('identity:account:load:start');
              break;
            case IdentityInitializationStage.accountLoadDone:
              AppFileLogger.log('identity:account:load:done');
              break;
            default:
              break;
          }
        },
      );
      AppFileLogger.log('identity:init:done');
      StartupDiagnostics.mark(
        'network_runtime:identity:done',
        engineRole: 'foreground',
      );
      AppFileLogger.log(
        '[network] identity:init:ready peerId=${identity.nodeId} '
        'accountId=${identity.accountId} endpointId=${identity.endpointId}',
      );

      AppFileLogger.log('[network] creating SessionCrypto');
      final sessionCrypto = SessionCrypto();
      AppFileLogger.log('[network] creating SignatureService');
      final signatures = SignatureService();
      AppFileLogger.log('[network] creating SessionManager');
      final sessions = SessionManager(
        peerIdentityStore: SecurePeerIdentityStore(
          secrets: storage.secretStore,
        ),
        identity: identity,
        crypto: sessionCrypto,
        signatures: signatures,
      );
      AppFileLogger.log('[network] sessions:ready');

      AppFileLogger.log('[network] creating RoutingTable');
      final routing = RoutingTable(identity.nodeId);
      AppFileLogger.log('[network] creating RecordStore');
      final records = RecordStore();
      AppFileLogger.log('[network] routing-records:ready');

      // ============================
      // TRANSPORT LAYER
      // ============================

      AppFileLogger.log('[network] creating TransportManager');
      final transport = TransportManager();
      AppFileLogger.log('[network] transport:ready');

      // ============================
      // OVERLAY NETWORK
      // ============================

      AppFileLogger.log('[network] creating OverlayRouter');
      final overlay = OverlayRouter(
        selfId: identity.nodeId,
        transport: transport,
        routing: routing,
        events: eventBus,
      );
      AppFileLogger.log('[network] overlay:ready');

      AppFileLogger.log('[network] creating MultiBootstrapSignalingService');
      final signaling = MultiBootstrapSignalingService(
        identity.nodeId,
        registerProofBuilder: () async {
          final timestampMs = DateTime.now().millisecondsSinceEpoch;
          final nonce = DateTime.now().microsecondsSinceEpoch.toString();
          final signingPublicKey = Uint8List.fromList(
            identity.signingPublicKey.bytes,
          );
          final canonicalPayload = jsonEncode(<String, dynamic>{
            'purpose': 'bootstrap-register',
            'protocol': '1',
            'peerId': identity.nodeId,
            'timestampMs': timestampMs,
            'nonce': nonce,
            'signingPublicKey': base64Encode(signingPublicKey),
            'identityProfile': identity.identityProfileJson(),
          });
          final signature = await signatures.sign(
            Uint8List.fromList(utf8.encode(canonicalPayload)),
            identity.signingKeyPair,
          );
          return BootstrapRegisterProof(
            scheme: 'peerlink-ed25519-v1',
            peerId: identity.nodeId,
            timestampMs: timestampMs,
            nonce: nonce,
            signingPublicKey: signingPublicKey,
            signature: signature,
            identityProfile: identity.identityProfileJson(),
          );
        },
      );
      AppFileLogger.log('[network] signaling:ready');

      AppFileLogger.log('[network] creating TurnAllocator');
      AppFileLogger.log('turn:init:start');
      final turnAllocator = TurnAllocator();
      onInitializationStage?.call(NetworkInitializationStage.turn);
      await turnAllocator.initialize();
      AppFileLogger.log('[network] turnAllocator:ready');
      AppFileLogger.log('turn:init:done');

      // ============================
      // DHT TRANSPORT
      // ============================

      late KademliaProtocol kademlia;

      AppFileLogger.log('[network] creating DhtTransport');
      final dhtTransport = DhtTransport(
        selfId: identity.nodeId,
        router: overlay,
        onMessage: (peerId, rpc) {
          kademlia.handleIncoming(peerId, rpc);
        },
      );
      AppFileLogger.log('[network] dhtTransport:ready');

      // ============================
      // KADEMLIA
      // ============================

      AppFileLogger.log('[network] creating KademliaProtocol');
      kademlia = KademliaProtocol(
        selfId: identity.nodeId,
        routingTable: routing,
        recordStore: records,
        transport: dhtTransport,
      );
      AppFileLogger.log('[network] kademlia:ready');

      // ============================
      // MESSAGING
      // ============================

      AppFileLogger.log('[network] creating HttpRelayClient');
      final relayClient = HttpRelayClient(servers: []);
      AppFileLogger.log('[network] creating PushApiClient');
      final pushApiClient = PushApiClient();
      AppFileLogger.log('[network] creating ReliableMessagingService');
      StartupDiagnostics.mark(
        'network_runtime:messaging:start',
        engineRole: 'foreground',
      );
      AppFileLogger.log('relay:init:start');
      final peerRelayDirectory = StoragePeerRelayDirectory(
        settings: storage.getSettings(),
      );
      final messaging = ReliableMessagingService(
        relayClient,
        sessions,
        identity.nodeId,
        enableEncryption: true,
        supportsLongRelayRetention: (endpoint) =>
            (_health ?? localHealth)?.relay.supportsLongRetention(endpoint),
        groupTransportAdmission: GroupTransportAdmission(
          storage.getGroupKeys(),
          ChatOutboundCodec(localPeerIdProvider: () => identity.nodeId),
          storage.getGroupMeta().readBoundedPath,
          identity.nodeId,
        ).allows,
        stateBox: storage.getSettings(),
        deliveryLedger: SqliteReliableDeliveryLedger(),
        peerRelayDirectory: peerRelayDirectory,
      );
      onInitializationStage?.call(NetworkInitializationStage.messaging);
      await messaging.initialize();
      if (Platform.isAndroid) {
        final declineSender = RelayCallNotificationControlSender(
          messaging: messaging,
          ownsMessaging: false,
        );
        _callNotificationDeclineRecovery = CallNotificationDeclineService(
          repository: CallLogRepository(storage: storage),
          sendControl: ({required peerId, required callId, required text}) =>
              declineSender.send(peerId: peerId, callId: callId, text: text),
        );
      }
      AppFileLogger.log('relay:init:done');
      StartupDiagnostics.mark(
        'network_runtime:messaging:done',
        engineRole: 'foreground',
      );
      AppFileLogger.log('[network] creating ChatService');
      final chat = ChatService(
        messaging,
        eventBus,
        peerRelayDirectory: peerRelayDirectory,
      );
      final accessControl = PeerAccessControlService(
        settingsBox: storage.getSettings(),
        contactsRepository: ContactsRepository(storage: storage),
      );
      final callControlTransport = ReliableCallControlAdapter(
        selfPeerId: identity.nodeId,
        chat: chat,
      );
      AppFileLogger.log('[network] creating CallService');
      final calls = CallService(
        proximityPort: Platform.isAndroid || Platform.isIOS
            ? PlatformCallProximityPort()
            : null,
        selfPeerId: identity.nodeId,
        signaling: signaling,
        turnAllocator: turnAllocator,
        callControlTransport: callControlTransport,
        isIncomingCallEnded: Platform.isAndroid
            ? CallLogRepository(storage: storage).isIncomingPushEnded
            : null,
        onExpiredIncomingCall: Platform.isAndroid
            ? ({required peerId, required callId}) async {
                await CallLogRepository(
                  storage: storage,
                ).recordExpiredIncomingCall(peerId: peerId, callId: callId);
                await AppBadgeService(storage: storage).syncFromStorage();
              }
            : null,
        onOutgoingCallEnded: ({required peerId, required callId}) =>
            node.sendCallEndPushEvent(calleeUserId: peerId, callId: callId),
        serversMergeOrchestrator: RuntimeServersMergeOrchestrator(
          settings: storage.getSettings(),
        ),
        incomingCallAccessDecision: (peerId) => accessControl.evaluateIncoming(
          peerId: peerId,
          type: IncomingInteractionType.call,
        ),
        outgoingCallAccessDecision: (peerId) => accessControl.evaluateOutgoing(
          peerId: peerId,
          type: IncomingInteractionType.call,
        ),
      );
      AppFileLogger.log('[network] messaging-chat:ready');

      // ============================
      // NODE
      // ============================

      AppFileLogger.log('[network] creating MeshNode');
      StartupDiagnostics.mark(
        'network_runtime:node:start',
        engineRole: 'foreground',
      );
      AppFileLogger.log('mesh:init:start');
      node = MeshNode(
        identity: identity,
        sessions: sessions,
        transport: transport,
        overlay: overlay,
        messaging: messaging,
        relayClient: relayClient,
        chat: chat,
        calls: calls,
        turnAllocator: turnAllocator,
        routing: routing,
        records: records,
        events: eventBus,
        kademlia: kademlia,
        signaling: signaling,
        pushApiClient: pushApiClient,
        settingsBox: storage.getSettings(),
        storage: storage,
        runtimeAdapterFactory: const DefaultMeshNodeRuntimeAdapterFactory(),
      );
      _ownedNode = node;
      messaging.setAcceptedGroupKeyControlHandler(
        node.sendAcceptedGroupKeyControlWake,
      );
      AppFileLogger.log('[network] node:constructed');
      chat.setServerMetadataProvider(node.collectRelayMessageServerMetadata);

      AppFileLogger.log('[network] node:initialize:start');
      onInitializationStage?.call(NetworkInitializationStage.node);
      await node.initialize();
      AppFileLogger.log('mesh:init:done');
      AppFileLogger.log('[network] node:initialize:ready');
      StartupDiagnostics.mark(
        'network_runtime:node:done',
        engineRole: 'foreground',
      );

      AppFileLogger.log('[network] creating NodeFacade');
      nodeFacade = NodeFacade(
        node: node,
        chat: chat,
        calls: calls,
        events: eventBus,
      );
      AppFileLogger.log('[network] facade:ready');

      final health =
          localHealth ??
          ServerHealthCoordinator(facade: nodeFacade, storage: storage);
      _health = localHealth == null ? health : null;
      relayClient.setAvailabilityLookup(health.relayAvailabilityFor);
      relayClient.setAvailabilityRefresh(health.refreshRelayEndpoints);
      relayClient.setAvailabilityReporter((endpoint, availability, source) {
        health.availability.observe(
          serverType: InfrastructureServerType.relay,
          endpoint: endpoint,
          availability: availability,
          source: source,
        );
      });
      relayClient.setWriteReceiptReporter(health.recordRelayWrite);
      node.configurePushRouting(
        candidates: () => health.routing
            .getCandidates(
              InfrastructureServerType.push,
              const InfrastructureRoutingContext(
                operation: InfrastructureOperation.pushEvent,
              ),
            )
            .candidates
            .map((candidate) => Uri.parse(candidate.endpoint))
            .toList(growable: false),
        reportAvailability: (endpoint, availability) {
          health.availability.observe(
            serverType: InfrastructureServerType.push,
            endpoint: endpoint.toString(),
            availability: availability,
            source: 'push_event',
          );
        },
      );
      signaling.setAvailabilityReporter((endpoint, availability) {
        health.availability.observe(
          serverType: InfrastructureServerType.bootstrap,
          endpoint: endpoint,
          availability: availability,
          source: 'bootstrap_connection',
        );
      });
      signaling.setRoutingCandidatesProvider((knownEndpoints) {
        final selected = health.routing
            .getCandidates(
              InfrastructureServerType.bootstrap,
              const InfrastructureRoutingContext(
                operation: InfrastructureOperation.bootstrapConnect,
                replicationPolicy: RoutingReplicationPolicy(
                  requiredSuccesses: 1,
                  maxTargets: 3,
                ),
              ),
            )
            .candidates
            .map((candidate) => candidate.endpoint)
            .toSet();
        final routed = knownEndpoints
            .where(selected.contains)
            .toList(growable: false);
        return routed.isEmpty ? knownEndpoints : routed;
      });
      turnAllocator.setAvailabilityLookup(health.turnAvailabilityFor);
      turnAllocator.setAvailabilityRefresh(health.refreshTurnUrls);
      turnAllocator.setRoutingCandidates(() {
        final routed = health.routing
            .getCandidates(
              InfrastructureServerType.turn,
              const InfrastructureRoutingContext(
                operation: InfrastructureOperation.turnAllocate,
                replicationPolicy: RoutingReplicationPolicy(
                  requiredSuccesses: 1,
                  maxTargets: 3,
                ),
              ),
            )
            .candidates
            .map((candidate) => candidate.endpoint)
            .toList(growable: false);
        return routed.isEmpty
            ? turnAllocator.serverConfigs.map((server) => server.url).toList()
            : routed;
      });
      AppFileLogger.log('[network] health:wired');

      await recoverPendingCallDeclines(reason: 'startup');

      AppFileLogger.log('[network] initialize:complete instance=$instanceId');
    } catch (e, stack) {
      AppFileLogger.log(
        '[network] initialize:error instance=$instanceId $e\n$stack',
      );
      rethrow;
    }
  }

  Future<CallNotificationDeclineRecoveryResult> recoverPendingCallDeclines({
    String reason = 'manual',
  }) async {
    final recovery = _callNotificationDeclineRecovery;
    if (recovery == null) {
      return const CallNotificationDeclineRecoveryResult(
        attempted: 0,
        completed: 0,
        failed: 0,
      );
    }
    final result = await recovery.recoverPending();
    if (result.attempted > 0) {
      AppFileLogger.log(
        '[call_notification] foreground durable recovery '
        'reason=$reason attempted=${result.attempted} '
        'completed=${result.completed} failed=${result.failed}',
      );
    }
    return result;
  }

  Future<bool> declineIncomingCallNotification({
    required String peerId,
    required String callId,
  }) async {
    final decline = _callNotificationDeclineRecovery;
    if (decline == null) throw StateError('Call decline runtime unavailable');
    return decline.decline(peerId: peerId, callId: callId);
  }

  /// Disposes the owned foreground graph once, including partial graphs left
  /// by a failed initialization.
  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    final health = _health;
    _health = null;
    await MainIsolateStallDiagnostics.measure(
      'network_runtime_dispose',
      () async {
        await health?.dispose();
      },
    );
    final node = _ownedNode;
    _ownedNode = null;
    await MainIsolateStallDiagnostics.measure(
      'network_runtime_dispose',
      () async {
        await node?.dispose();
      },
    );
  }
}
