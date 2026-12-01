import 'package:test/test.dart';

import 'architecture_test_utils.dart';

void main() {
  test('Reliable reports quorum acceptance without serializing a push', () {
    final reliable = dartSourcesUnder(const ['lib/core/messaging']).singleWhere(
      (source) => source.path.endsWith('/reliable_messaging_service.dart'),
    );
    expect(reliable.content, contains('AcceptedGroupKeyControl'));
    for (final pushField in ['direct_update', 'control_wakeup', 'wakeUpOnly']) {
      expect(reliable.content, isNot(contains(pushField)));
    }
    expect(
      reliable.imports().map((import) => import.resolvePeerlinkPath()),
      everyElement(isNot(contains('/push/'))),
    );
  });

  test(
    'NetworkDependencies.create remains limited to current bootstrap entrypoints',
    () {
      final counts = constructorCallCounts(
        dartSourcesUnder(const ['lib']),
        'NetworkDependencies.create',
      );

      expect(
        counts,
        equals(const {'lib/app/composition/app_composition_root.dart': 1}),
      );
    },
  );

  test('NetworkDependencies does not keep singleton runtime state', () {
    final source = dartSourcesUnder(const ['lib/core/runtime']).singleWhere(
      (source) => source.path == 'lib/core/runtime/network_dependencies.dart',
    );

    expect(source.content, isNot(contains('static NetworkDependencies?')));
    expect(
      source.content,
      isNot(contains('static Future<NetworkDependencies>?')),
    );
  });

  test('main owns one persistent UI shell instead of switching app roots', () {
    final source = dartSourcesUnder(const [
      'lib',
    ]).singleWhere((source) => source.path == 'lib/main.dart');

    expect(source.content, contains('UiShell('));
    expect(source.content, isNot(contains('LocalUiApp(')));
    expect(source.content, isNot(contains('UiApp(')));
  });

  test('the persistent shell always builds one production UI graph', () {
    final shell = dartSourcesUnder(const [
      'lib/ui',
    ]).singleWhere((s) => s.path == 'lib/ui/ui_shell.dart');
    expect(RegExp(r'UiApp\(').allMatches(shell.content), hasLength(1));
    expect(shell.content, isNot(contains('runtime.dependencies')));
    expect(shell.content, isNot(contains('LocalUiApp')));
    expect(shell.content, isNot(contains('Navigator(')));
    final root = dartSourcesUnder(const ['lib/app/composition']).singleWhere(
      (s) => s.path == 'lib/app/composition/app_composition_root.dart',
    );
    final runtimeFactory = root.content
        .split('Future<AppDependencies> createRuntimeDependencies')
        .last
        .split('createHeadlessMessageRuntime')
        .first;
    expect(runtimeFactory, isNot(contains('AppUiDependencies.create')));
    expect(runtimeFactory, isNot(contains('ChatController(')));
    final ui = dartSourcesUnder(const [
      'lib/ui',
    ]).singleWhere((s) => s.path == 'lib/ui/ui_app.dart');
    expect(ui.content, isNot(contains('NodeFacade')));
    expect(ui.content, contains('widget.local.ui'));
    expect(ui.content, isNot(contains('AppUiDependencies.create')));
  });

  test(
    'local presentation composition remains free of network runtime debt',
    () {
      final source = dartSourcesUnder(const ['lib/app/composition'])
          .singleWhere(
            (source) =>
                source.path ==
                'lib/app/composition/app_local_dependencies.dart',
          );

      expect(source.content, isNot(contains('NetworkDependencies')));
      expect(source.content, isNot(contains('NodeFacade')));
    },
  );

  test('production NodeFacade consumers do not grow beyond the baseline', () {
    final consumers = dartSourcesUnder(const ['lib'])
        .where(
          (source) => source.imports().any(
            (import) =>
                import.resolvePeerlinkPath() ==
                'lib/core/node/node_facade.dart',
          ),
        )
        .map((source) => source.path)
        .toSet();

    expect(
      consumers.difference(_nodeFacadeConsumerBaseline),
      isEmpty,
      reason:
          'NodeFacade is migration debt. New production consumers must use '
          'narrow capability APIs; the baseline may only shrink.',
    );
  });

  test(
    'production StorageService construction does not grow outside baseline',
    () {
      final counts = constructorCallCounts(
        dartSourcesUnder(const ['lib']),
        'StorageService',
      );

      expect(
        counts,
        equals(const {
          'lib/app/composition/app_composition_root.dart': 1,
          // Separate build-selected isolated NSE workload root, never Runner.
          'lib/app/composition/ios_nse_real_workload_composition.dart': 1,
          // Explicit isolated Runner entrypoint; never ordinary main.dart.
          'lib/app/background/ios_shared_storage_fixture.dart': 1,
          // Three explicit leased constructions: bounded NSE; foreground
          // preparation (disposed before SH handoff); ready Runner lifetime.
          // Route/lease integration tests forbid concurrent writable roots.
          'lib/app/composition/shared_storage_composition.dart': 3,
          // Test-only maintenance metrics use StorageService's named
          // constructor; platform background construction uses a tear-off.
          'lib/core/runtime/storage_service.dart': 1,
        }),
        reason:
            'Production storage may be created only by app/bootstrap '
            'entrypoints. The Firebase background handler is a separate '
            'background isolate composition root.',
      );
    },
  );

  test('migrated app coordinators depend on narrow node capability APIs', () {
    final sources = dartSourcesUnder(const [
      'lib/app/calls',
      'lib/app/deep_links',
      'lib/app/push',
    ]);
    final violations = <String>[];
    for (final source in sources) {
      for (final import in source.imports()) {
        final resolved = import.resolvePeerlinkPath();
        if (resolved == 'lib/core/node/node_facade.dart') {
          violations.add(import.location);
        }
      }
    }

    expect(
      violations,
      isEmpty,
      reason:
          'Migrated app coordinators should receive CallsApi, NetworkApi, '
          'IdentityApi, or other narrow node contracts instead of NodeFacade.',
    );
  });

  test(
    'InviteFlowCoordinator depends on InviteApi, not HTTP infrastructure',
    () {
      final source = dartSourcesUnder(const ['lib/app/invites']).singleWhere(
        (source) =>
            source.path == 'lib/app/invites/invite_flow_coordinator.dart',
      );
      final imports = source
          .imports()
          .map((import) => import.resolvePeerlinkPath())
          .whereType<String>()
          .toSet();

      expect(imports, contains('features/invites/application/invite_api.dart'));
      expect(
        imports,
        isNot(
          contains(
            'features/invites/infrastructure/invite_manifest_client.dart',
          ),
        ),
      );
      expect(
        imports.where((path) => path.startsWith('ui/')),
        isEmpty,
        reason:
            'InviteFlowCoordinator is app orchestration and must receive UI '
            'workflows through narrow commands, not UI implementations.',
      );
    },
  );

  test('ChatControllerComposition uses narrow ports instead of callbacks', () {
    final composition = dartSourcesUnder(const ['lib/app/composition'])
        .singleWhere(
          (source) =>
              source.path ==
              'lib/app/composition/chat_controller_composition.dart',
        );
    final dependencies =
        dartSourcesUnder(const ['lib/features/chat/application']).singleWhere(
          (source) =>
              source.path ==
              'lib/features/chat/application/chat_controller_dependencies.dart',
        );

    final callbackParameters = RegExp(
      r'required\s+(?:Future<[^>]+>|void|bool|int|String|Chat|Message)'
      r'\s+Function\s*\(',
    );

    expect(
      callbackParameters.allMatches(composition.content),
      isEmpty,
      reason:
          'ChatControllerComposition.create must receive cohesive chat ports, '
          'not a giant callback signature from ChatController.',
    );
    expect(
      callbackParameters.allMatches(dependencies.content),
      isEmpty,
      reason:
          'ChatControllerDependenciesFactory must expose cohesive chat ports, '
          'not a giant callback signature from ChatController.',
    );
  });

  test('composition modules do not contain imperative business control flow', () {
    final violations = <String>[];
    final businessControlFlow = RegExp(
      r'\b(?:if|for|while|switch|try|catch)\s*(?:\(|\{)',
    );

    for (final source in dartSourcesUnder(const ['lib/app/composition'])) {
      if (source.path ==
              'lib/app/composition/ios_nse_admission_composition.dart' ||
          source.path ==
              'lib/app/composition/ios_nse_production_catchup_composition.dart') {
        // Existing-only admission and a borrowed capability lifetime. Business
        // validation, persistence and ACK remain in canonical/Reliable/Chat.
        for (final forbidden in [
          'StorageService(',
          'IdentityService(',
          'SessionManager(',
          'HttpRelayClient(',
          'ReliableMessagingService(',
          'NodeFacade',
          "'/relay/",
          '.execute(',
        ]) {
          expect(source.content, isNot(contains(forbidden)));
        }
        if (source.path.endsWith('/ios_nse_admission_composition.dart')) {
          expect(source.content, contains('.attestSharedComplete('));
          expect(source.content, contains('await handle.release()'));
        } else {
          expect(source.content, contains('runNseProductionAdmission('));
          expect(
            source.content,
            contains('IosNseRelayCatchupComposition.withSharedStorage('),
          );
          expect(
            source.content,
            contains('execution.limits.maxBlobBytes != 0'),
          );
        }
        continue;
      }
      if (source.path ==
          'lib/app/composition/ios_nse_relay_catchup_composition.dart') {
        // Bounded assembly owns partial construction, callback wiring and
        // settling/disposal. Reliable/Chat remain the business workflow owners.
        expect(source.content, contains('messaging.createBoundedInbound('));
        expect(source.content, contains('await pipeline?.waitForIdle()'));
        expect(source.content, contains('await messaging.dispose()'));
        expect(source.content, isNot(contains('StorageService(')));
        expect(source.content, isNot(contains('SessionManager(')));
        expect(source.content, isNot(contains('GroupKeyService(')));
        expect(source.content, isNot(contains("'/relay/")));
        expect(source.content, isNot(contains('NodeFacade')));
        continue;
      }
      if (source.path ==
          'lib/app/composition/shared_storage_composition.dart') {
        // Capability assembly owns partial-construction cleanup and readiness
        // admission. Migration/media business decisions stay with existing
        // canonical owners; transport/Chat/ACK workflows must not appear here.
        expect(source.content, isNot(contains('ReliableMessagingService(')));
        expect(source.content, isNot(contains('HttpRelayClient(')));
        expect(source.content, isNot(contains('NodeFacade')));
        expect(source.content, contains('await storage?.dispose()'));
        expect(source.content, contains('await shared.release()'));
        continue;
      }
      if (source.path ==
          'lib/app/composition/ios_nse_real_workload_composition.dart') {
        // Build-only acceptance harness asserts workload invariants and owns
        // partial-construction cleanup; no production workflow is duplicated.
        continue;
      }
      if (source.path == 'lib/app/composition/headless_message_runtime.dart') {
        // Resource assembly needs try/finally-equivalent cleanup when a
        // minimal background graph is only partially created.
        continue;
      }
      if (businessControlFlow.hasMatch(source.content)) {
        violations.add(source.path);
      }
    }

    expect(
      violations,
      isEmpty,
      reason:
          'Composition may construct and connect services, but business '
          'decisions and imperative workflows belong to application services.',
    );
  });

  test('ChatControllerDependencies exposes grouped dependency surface', () {
    final source = dartSourcesUnder(const ['lib/features/chat/application'])
        .singleWhere(
          (source) =>
              source.path ==
              'lib/features/chat/application/chat_controller_dependencies.dart',
        );
    final classMatch = RegExp(
      r'class\s+ChatControllerDependencies\s*\{([\s\S]*?)\n\}',
    ).firstMatch(source.content);

    expect(classMatch, isNotNull);

    final topLevelFields = RegExp(
      r'^\s*final\s+Chat[A-Za-z]+Dependencies\s+\w+;',
      multiLine: true,
    ).allMatches(classMatch!.group(1)!);

    expect(
      topLevelFields.length,
      lessThanOrEqualTo(6),
      reason:
          'ChatControllerDependencies must expose grouped application-level '
          'dependency contracts instead of dozens of individual services.',
    );
  });

  test('migrated runtime support services avoid NodeFacade', () {
    final sources = dartSourcesUnder(const [
      'lib/core/runtime',
    ]).where((source) => _migratedRuntimeSupportServices.contains(source.path));
    final violations = <String>[];

    for (final source in sources) {
      for (final import in source.imports()) {
        if (import.resolvePeerlinkPath() == 'lib/core/node/node_facade.dart') {
          violations.add(import.location);
        }
      }
    }

    expect(
      violations,
      isEmpty,
      reason:
          'Migrated runtime support services should depend on narrow node '
          'capability APIs instead of unrestricted NodeFacade.',
    );
  });
}

const _migratedRuntimeSupportServices = {
  'lib/core/runtime/app_data_cleaner_service.dart',
  'lib/core/runtime/bootstrap_servers_service.dart',
  'lib/core/runtime/relay_servers_service.dart',
  'lib/core/runtime/server_health_coordinator.dart',
  'lib/core/runtime/turn_servers_service.dart',
};

const _nodeFacadeConsumerBaseline = {
  'lib/app/composition/app_dependencies.dart',
  'lib/app/composition/app_ui_dependencies.dart',
  'lib/app/composition/chat_runtime_node_adapter.dart',
  'lib/app/composition/profile_avatar_node_adapter.dart',
  'lib/core/runtime/network_dependencies.dart',
  'lib/core/runtime/push_device_registration_service.dart',
  'lib/features/calls/platform/ios_callkit_service.dart',
  'lib/main.dart',
  'lib/ui/ui_app.dart',
};
