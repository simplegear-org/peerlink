import 'dart:io';

import 'package:test/test.dart';

void main() {
  String source(String path) => File(path).readAsStringSync();

  test(
    'foreground and headless construct one shared concrete inbound pipeline',
    () {
      final foreground = source(
        'lib/app/composition/chat_controller_composition.dart',
      );
      final headless = source(
        'lib/app/composition/headless_message_runtime.dart',
      );
      final composition = source(
        'lib/app/composition/chat_inbound_application_composition.dart',
      );
      for (final caller in [foreground, headless]) {
        expect(caller, contains('ChatInboundApplicationComposition.create('));
        expect(caller, isNot(contains('ChatGroupInboundCoordinator(')));
        expect(caller, isNot(contains('ChatInboundApplicationPorts(')));
      }
      for (final binding in [
        'handleIncomingGroupInvite: groups.handleInvite',
        'handleIncomingGroupKey: groups.handleKey',
        'handleIncomingGroupMembersUpdate:',
        'handleIncomingGroupMessage: groups.handleMessage',
        'handleIncomingGroupSecureMessage:',
        'handleIncomingGroupChatDelete:',
        'ChatInboundStateAdapter(',
        'GroupMessageCryptoService(',
      ]) {
        expect(composition, contains(binding));
      }
      expect(composition, isNot(contains('ignoreMessage')));
      expect(composition, isNot(contains('createHeadless')));
      expect(
        composition,
        isNot(
          matches(
            RegExp(
              r'handleIncomingGroup\w+\s*:\s*\([^;]+?\)\s*(?:async\s*)?\{\s*\}',
            ),
          ),
        ),
      );
    },
  );

  test('transitive headless import graph excludes full runtime owners', () {
    final pending = [
      'lib/app/composition/headless_message_runtime.dart',
      'lib/app/background/android_fcm_background_handler.dart',
      'lib/app/background/android_background_fetch_handler.dart',
    ];
    final visited = <String>{};
    const forbidden = [
      'network_dependencies.dart',
      'node_facade.dart',
      'mesh_node.dart',
      'chat_controller.dart',
      'call_service.dart',
      'turn_allocator.dart',
      'kademlia_protocol.dart',
      'overlay_router.dart',
      'multi_bootstrap_signaling_service.dart',
    ];
    while (pending.isNotEmpty) {
      final path = pending.removeLast();
      if (!visited.add(path)) continue;
      expect(
        forbidden.any((name) => path.endsWith('/$name')),
        false,
        reason: path,
      );
      final content = source(path);
      for (final match in RegExp(
        r"(?:import|export)\s+'([^']+)'",
      ).allMatches(content)) {
        final target = match.group(1)!;
        final resolved = target.startsWith('package:peerlink/')
            ? target.replaceFirst('package:peerlink/', 'lib/')
            : !target.contains(':')
            ? File.fromUri(File(path).absolute.uri.resolve(target)).path
            : null;
        if (resolved == null || !File(resolved).existsSync()) continue;
        final relative = resolved.startsWith(Directory.current.path)
            ? resolved.substring(Directory.current.path.length + 1)
            : resolved;
        pending.add(relative);
      }
    }
  });

  test('headless runtime uses lightweight storage open', () {
    final source = File(
      'lib/app/background/headless_message_runtime_owner.dart',
    ).readAsStringSync();

    expect(source, contains('await storage.initLightweight();'));
    expect(source, isNot(contains('await storage.init();')));
  });

  test('local UI has one foreground messaging owner before relay catch-up', () {
    final main = source('lib/main.dart');
    final composition = source('lib/app/composition/app_composition_root.dart');

    expect(
      main.indexOf('ui:ready'),
      lessThan(main.indexOf('_startOptionalNetworkStartup(')),
    );
    expect(main, isNot(contains('await _startEarlyColdStartCatchUp(')));
    expect(main, contains('[background_sync_timing] bootstrap_ready'));
    expect(main, isNot(contains('createEarlyColdStartRuntime(')));
    expect(composition, contains('createHeadlessMessageRuntime({'));
  });

  test(
    'diagnostic filesystem initialization cannot gate the first Flutter frame',
    () {
      final main = source('lib/main.dart');
      expect(
        main,
        isNot(contains('await AppFileLogger.instance.initialize();')),
      );
      expect(
        main.indexOf('runApp(const _BootstrapApp());'),
        lessThan(
          RegExp(
            r'unawaited\(\s*AppFileLogger\.instance\.initialize\(',
          ).firstMatch(main)!.start,
        ),
      );
    },
  );

  test('iOS callbacks do not mutate historical diagnostic files', () {
    final native = source('ios/Runner/AppDelegate.swift');
    final start = native.indexOf('private func logPushDiagnostic');
    final diagnostic = native.substring(
      start,
      native.indexOf('@discardableResult', start),
    );
    expect(diagnostic, contains('NSLog'));
    expect(diagnostic, isNot(contains('FileHandle')));
    expect(native, isNot(contains('writeToPeerlinkAppLog')));
    expect(native, isNot(contains('appendingPathComponent(".peerlink/logs")')));
  });

  test('startup screen exposes the current localized bootstrap stage', () {
    final main = source('lib/main.dart');
    final loadingScreen = main.substring(main.indexOf('Widget _buildHome('));
    expect(loadingScreen, contains('Text(_bootstrapStage,'));
  });

  test('stored server application cannot block the first local UI', () {
    final main = source('lib/main.dart');
    final bootstrap = main.substring(
      main.indexOf('Future<void> _bootstrap()'),
      main.indexOf('Future<void> _observeNetworkRuntimeState('),
    );
    expect(
      bootstrap,
      isNot(contains('await _applyServersFromStorageToRuntime')),
    );
    expect(
      bootstrap.indexOf('_appDependencies = appDependencies;'),
      lessThan(bootstrap.indexOf('_startOptionalNetworkStartup(')),
    );
    final startup = bootstrap.substring(
      bootstrap.indexOf('// Local UI is already interactive'),
    );
    expect(
      startup.indexOf('configureRelayServers(_storedRelayServers(storage))'),
      lessThan(startup.indexOf('.requestSync(')),
    );
    expect(
      startup.indexOf('.requestSync('),
      lessThan(startup.indexOf('_startOptionalNetworkStartup(')),
    );
    expect(main, isNot(contains('_ensureGlobalNodeFacade')));
  });

  test('connectivity observation runs only after local UI readiness', () {
    final main = source('lib/main.dart');
    final observer = main.substring(
      main.indexOf('Future<void> _observeNetworkRuntimeState('),
      main.indexOf('Future<void> _initializeOptionalFcm('),
    );
    expect(observer, contains('Connectivity().checkConnectivity()'));
    expect(
      main.indexOf('ui:ready'),
      lessThan(main.indexOf('_observeNetworkRuntimeState(')),
    );
  });

  test(
    'identity startup is local-only and network startup is backgrounded',
    () {
      final identity = source('lib/core/security/identity_service.dart');
      final main = source('lib/main.dart');
      expect(identity, isNot(contains("import 'dart:io'")));
      expect(identity, isNot(contains('package:http')));
      expect(identity, isNot(contains('WebSocket')));
      expect(identity, isNot(contains('Firebase')));
      expect(main, contains('NetworkRuntimeState.offline'));
      expect(main, contains('_startOptionalNetworkStartup('));
    },
  );

  test('inbound application service has no full runtime or UI dependency', () {
    final service = source(
      'lib/features/chat/application/chat_inbound_application_service.dart',
    );
    for (final forbidden in const <String>[
      'NodeFacade',
      'ChatController',
      'MeshNode',
      'CallService',
      'TurnAllocator',
      'Kademlia',
      'OverlayRouter',
      'Bootstrap',
      'Presence',
    ]) {
      expect(service, isNot(contains(forbidden)));
    }
    expect(service, contains('ChatInboundApplicationPorts'));
    expect(service, contains('_inboundService.handleIncomingMessage'));
  });

  test('subscription coordinator delegates delivery to application service', () {
    final coordinator = source(
      'lib/features/chat/application/chat_inbound_subscription_coordinator.dart',
    );

    expect(coordinator, contains('applicationService.handle(event.payload)'));
    expect(coordinator, isNot(contains('handleIncomingGroupInvite')));
    expect(coordinator, isNot(contains('handleIncomingGroupSecureMessage')));
  });

  test('inbound composition has no UI or full-runtime dependency', () {
    final composition = source(
      'lib/app/composition/chat_inbound_application_composition.dart',
    );
    for (final forbidden in const <String>[
      'ChatController',
      'NodeFacade',
      'MeshNode',
      'NetworkDependencies',
      'CallService',
    ]) {
      expect(composition, isNot(contains(forbidden)));
    }
    expect(composition, contains('ChatInboundApplicationService'));
  });

  test(
    'headless message runtime cannot import the foreground runtime graph',
    () {
      final runtime = source(
        'lib/app/composition/headless_message_runtime.dart',
      );
      for (final forbidden in const <String>[
        'NetworkDependencies',
        'NodeFacade',
        'MeshNode',
        'ChatController',
        'CallService',
        'TurnAllocator',
        'KademliaProtocol',
        'OverlayRouter',
        'MultiBootstrapSignalingService',
      ]) {
        expect(runtime, isNot(contains(forbidden)));
      }
      expect(runtime, contains('messaging.setIncomingHandler'));
      expect(runtime, contains('application.service.handle'));
    },
  );
}
