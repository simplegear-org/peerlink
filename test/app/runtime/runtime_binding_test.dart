import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/app/composition/app_dependencies.dart';
import 'package:peerlink/app/composition/app_local_dependencies.dart';
import 'package:peerlink/app/composition/network_runtime_state.dart';
import 'package:peerlink/app/runtime/runtime_binding.dart';
import 'package:peerlink/app/runtime/late_bound_node_ports.dart';
import 'package:peerlink/core/node/node_facade.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/signaling/signaling_service.dart';
import 'package:peerlink/core/runtime/terms_acceptance_service.dart';
import 'package:peerlink/core/node/peer_presence.dart';
import 'package:peerlink/core/runtime/network_dependencies.dart';
import 'package:peerlink/core/runtime/network_event.dart';
import 'package:peerlink/core/runtime/network_event_bus.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/ui/state/app_appearance_controller.dart';
import 'package:peerlink/ui/state/app_locale_controller.dart';

class MemoryIdentityKeys implements IdentityKeyStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

/// Test-only capability source; no production fake node is constructed.
class TestNode extends Fake implements NodeFacade {
  @override
  CallState get callState => CallState.idle;
  @override
  Stream<CallState> get callStateStream => const Stream.empty();
  @override
  Future<Map<String, dynamic>?> fetchModerationStatus() async => null;
  @override
  SignalingConnectionStatus get bootstrapConnectionStatus =>
      SignalingConnectionStatus.disconnected;
  @override
  String? get bootstrapLastError => null;
  @override
  Stream<SignalingConnectionStatus> get bootstrapConnectionStatusStream =>
      bootstrapStatus.stream;
  @override
  Stream<String?> get bootstrapLastErrorStream => const Stream.empty();
  @override
  Stream<List<String>> get discoveredPeersStream => const Stream.empty();
  final bootstrapStatus =
      StreamController<SignalingConnectionStatus>.broadcast();
  final bus = NetworkEventBus();
  final presence = StreamController<PeerPresenceUpdate>.broadcast();
  final connected = StreamController<String>.broadcast();
  final disconnected = StreamController<String>.broadcast();
  @override
  Stream<PeerPresenceUpdate> get peerPresenceStream => presence.stream;
  @override
  Stream<String> get peerConnectedStream => connected.stream;
  @override
  Stream<String> get peerDisconnectedStream => disconnected.stream;
  @override
  NetworkEventHandlerRegistration addMessageEventHandler(
    NetworkEventHandler handler,
  ) => bus.addAwaitableHandler(handler);
  Future<void> disposeTest() async {
    await bootstrapStatus.close();
    await bus.dispose();
    await presence.close();
    await connected.close();
    await disconnected.close();
  }
}

class TestNetwork extends Fake implements NetworkDependencies {
  TestNetwork(this.nodeFacade);
  @override
  final NodeFacade nodeFacade;
  int disposals = 0;
  @override
  Future<void> dispose() async {
    disposals++;
  }
}

class LocalGraphFixture {
  late Directory directory;
  late AppBaseDependencies base;
  late AppLocalDependencies local;
  final node = TestNode();
  late TestNetwork network;
  late AppDependencies dependencies;

  Future<void> initialize() async {
    directory = await Directory.systemTemp.createTemp('peerlink-ui-bind-');
    final storage = StorageService();
    await storage.initForTesting(rootDirectory: directory);
    await TermsAcceptanceService.forStorage(storage).acceptCurrentVersion();
    final identity = IdentityService(keyStore: MemoryIdentityKeys());
    await identity.initialize();
    base = AppBaseDependencies(
      storage: storage,
      identity: identity,
      appearanceController: AppAppearanceController(storage: storage),
      localeController: AppLocaleController(storage: storage),
    );
    local = AppLocalDependencies(storage: storage, localIdentity: identity);
    await local.ui.chatController.waitUntilLocalReady();
    await local.ui.avatarService.restoreLocalCache();
    await local.ui.settingsController.initialize();
    network = TestNetwork(node);
    dependencies = AppDependencies(
      base: base,
      local: local,
      network: network,
      backgroundMessageSync: BackgroundMessageSyncCoordinator(
        pollRelay: ({relayServers}) async => 0,
      ),
      networkRuntimeState: ValueNotifier(NetworkRuntimeState.initializing),
    );
  }

  Future<void> dispose() async {
    await dependencies.dispose();
    await node.disposeTest();
    await StorageService.resetForTesting();
    await directory.delete(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'concurrent creation joins; same runtime binds once and controller identity survives',
    () async {
      final fixture = LocalGraphFixture();
      await fixture.initialize();
      final binding = RuntimeBinding();
      final controller = fixture.local.ui.chatController;
      final completer = Completer<AppDependencies>();
      var creations = 0;
      Future<AppDependencies> create() {
        creations++;
        return completer.future;
      }

      final first = binding.createAndBind(create);
      final second = binding.createAndBind(create);
      expect(identical(first, second), isTrue);
      expect(binding.phase, RuntimeBindingPhase.binding);
      completer.complete(fixture.dependencies);
      await first;
      binding.bind(fixture.dependencies);
      await binding.createAndBind(create);
      expect(creations, 1);
      expect(binding.phase, RuntimeBindingPhase.bound);
      expect(
        identical(controller, fixture.dependencies.ui.chatController),
        isTrue,
      );
      binding.dispose();
      await fixture.dispose();
    },
  );

  test(
    'failed creation leaves local UI alive and retries successfully',
    () async {
      final fixture = LocalGraphFixture();
      await fixture.initialize();
      final binding = RuntimeBinding();
      final controller = fixture.local.ui.chatController;
      await expectLater(
        binding.createAndBind(() async => throw StateError('failed')),
        throwsStateError,
      );
      expect(binding.phase, RuntimeBindingPhase.notBound);
      expect(binding.state, NetworkRuntimeState.degraded);
      expect(fixture.network.disposals, 0);
      await controller.createDirectChat(peerId: 'peer', name: 'Local chat');
      await binding.createAndBind(() async => fixture.dependencies);
      expect(identical(controller, fixture.local.ui.chatController), isTrue);
      expect(controller.chats['peer']?.name, 'peer');
      binding.dispose();
      await fixture.dispose();
    },
  );

  test(
    'subscriptions opened offline receive bootstrap state after bind',
    () async {
      final source = TestNode();
      final port = LateBoundNetworkPort();
      final statuses = <SignalingConnectionStatus>[];
      final subscription = port.bootstrapConnectionStatusStream.listen(
        statuses.add,
      );
      port.bind(source);
      source.bootstrapStatus.add(SignalingConnectionStatus.connected);
      await Future<void>.delayed(Duration.zero);
      expect(
        statuses,
        containsAllInOrder([
          SignalingConnectionStatus.disconnected,
          SignalingConnectionStatus.connected,
        ]),
      );
      expect(statuses.last, SignalingConnectionStatus.connected);
      await subscription.cancel();
      await port.dispose();
      await source.disposeTest();
    },
  );

  test('remote call before bind returns a typed notReady error', () async {
    await expectLater(
      LateBoundCallsPort().startCall('peer'),
      throwsA(isA<NetworkNotReady>()),
    );
  });

  test(
    'stable event port awaits durable handling and detaches on disposal',
    () async {
      final source = TestNode();
      final port = LateBoundEventsPort();
      final saved = Completer<void>();
      var handled = false;
      port.addMessageEventHandler((_) async {
        await saved.future;
        handled = true;
      });
      port.bind(source);
      final event = NetworkEvent(
        type: NetworkEventType.messageReceived,
        payload: 'payload',
      );
      final delivery = source.bus.emitAndWait(event);
      await Future<void>.delayed(Duration.zero);
      expect(handled, isFalse);
      var detached = false;
      final disposal = port.dispose().then((_) => detached = true);
      await Future<void>.delayed(Duration.zero);
      expect(detached, isFalse);
      saved.complete();
      await delivery;
      await disposal;
      expect(handled, isTrue);
      expect(detached, isTrue);
      expect(source.bus.hasAwaitableHandlers, isFalse);
      await source.disposeTest();
    },
  );
}
