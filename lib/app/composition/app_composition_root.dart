// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';
import 'durable_badge_composition.dart';
import 'shared_storage_composition.dart';

import 'package:flutter/foundation.dart';
import 'package:peerlink/core/notification/app_badge_service.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/core/notification/notification_service.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/network_dependencies.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/storage_migration_progress.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/ui/state/app_appearance_controller.dart';
import 'package:peerlink/ui/state/app_locale_controller.dart';

import 'app_dependencies.dart';
import 'app_local_dependencies.dart';

import 'headless_message_runtime.dart';
import 'network_runtime_state.dart';
import 'package:peerlink/core/security/identity_service.dart';
import '../../features/media/infrastructure/sdk_media_picker.dart';

typedef StorageServiceFactory = FutureOr<StorageService> Function();
typedef NetworkDependenciesFactory =
    Future<NetworkDependencies> Function({required StorageService storage});

class AppCompositionRoot {
  AppCompositionRoot({
    StorageServiceFactory? storageFactory,
    NetworkDependenciesFactory? networkFactory,
    void Function(NetworkInitializationStage)? onRuntimeInitializationStage,
    void Function(IdentityInitializationStage)? onIdentityInitializationStage,
    void Function(StorageMigrationProgress)? onMigrationProgress,
  }) : _storageFactory =
           storageFactory ??
           (() => _defaultStorage(
             foreground: true,
             onMigrationProgress: onMigrationProgress,
           )),
       _headlessStorageFactory =
           storageFactory ?? (() => _defaultStorage(foreground: false)),
       _networkFactory = networkFactory,
       _onRuntimeInitializationStage = onRuntimeInitializationStage,
       _onIdentityInitializationStage = onIdentityInitializationStage;

  final StorageServiceFactory _storageFactory;
  final StorageServiceFactory _headlessStorageFactory;

  static Future<StorageService> _defaultStorage({
    required bool foreground,
    void Function(StorageMigrationProgress)? onMigrationProgress,
  }) =>
      // Device Release supplies the shared gate through the common build owner.
      // NSE entrypoint selection remains a separate native build boundary.
      Platform.isIOS &&
          const bool.fromEnvironment('PEERLINK_PRODUCTION_SHARED_STORAGE')
      ? SharedStorageComposition.openProductionRunner(
          foreground: foreground,
          existingOnly: const bool.fromEnvironment(
            'PEERLINK_EXISTING_SHARED_STORAGE_ONLY',
          ),
          onMigrationProgress: onMigrationProgress,
        )
      : Future.value(StorageService(onMigrationProgress: onMigrationProgress));

  final NetworkDependenciesFactory? _networkFactory;
  final void Function(NetworkInitializationStage)?
  _onRuntimeInitializationStage;
  final void Function(IdentityInitializationStage)?
  _onIdentityInitializationStage;

  Future<AppBaseDependencies> createBaseDependencies() =>
      AppFileLogger.context.trace(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.admission,
        _createBaseDependencies,
        captureFailure: true,
      );

  Future<AppBaseDependencies> _createBaseDependencies() async {
    AppFileLogger.log('local:storage:init:start');
    AppFileLogger.log('[composition] creating StorageService');
    final storage = await _storageFactory();
    return _initializeBase(storage).onError((
      Object error,
      StackTrace stackTrace,
    ) async {
      await storage.dispose();
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  Future<AppBaseDependencies> _initializeBase(StorageService storage) async {
    AppFileLogger.log('[composition] initializing StorageService');
    await storage.init();
    StartupDiagnostics.mark('storage:ready', engineRole: 'foreground');
    AppFileLogger.log('local:storage:init:done');
    AppFileLogger.log('[background_sync_timing] storage_ready');
    NotificationService.instance.configureStorage(storage);
    await AppFileLogger.configureFromStorage(storage);
    const chatSummaryStore = ChatDatabaseSummaryStore();
    final badgeService = AppBadgeService(
      storage: storage,
      loadDurableTotal: Platform.isIOS
          ? () async => (await DurableBadgeComposition.read(
              storage: storage,
              diagnostic: AppFileLogger.context,
              check: () {},
            )).total
          : null,
      loadUnreadMessagesCount: chatSummaryStore.unreadMessagesCount,
    );
    await badgeService.syncOnStartup(optional: Platform.isIOS);
    AppFileLogger.log('[composition] StorageService initialized');

    final appearanceController = AppAppearanceController(storage: storage);
    await appearanceController.initialize();
    final localeController = AppLocaleController(storage: storage);
    await localeController.initialize();

    final identity = IdentityService(
      keyStore: SecureIdentityKeyStore(secrets: storage.secretStore),
    );
    await identity.initialize(
      onInitializationStage: _onIdentityInitializationStage,
    );
    await SharedStorageComposition.publishReleaseReadiness();
    return AppBaseDependencies(
      mediaPicker: SdkMediaPicker(importer: storage, access: storage),
      identity: identity,
      storage: storage,
      appearanceController: appearanceController,
      localeController: localeController,
    );
  }

  /// Composes only local, durable presentation ports. It must stay free of
  /// `NetworkDependencies` so the first interactive frame is not coupled to
  /// identity, sockets, relay or plugin setup.
  Future<AppLocalDependencies> createLocalDependencies(
    AppBaseDependencies base,
  ) async {
    AppFileLogger.log('local_dependencies:start');
    final local = AppLocalDependencies(
      storage: base.storage,
      localIdentity: base.identity,
    );
    await local.ui.chatController.waitUntilLocalReady();
    await local.ui.avatarService.restoreLocalCache();
    AppFileLogger.log('local_dependencies:done');
    return local;
  }

  Future<AppDependencies> createRuntimeDependencies({
    required AppBaseDependencies base,
    required AppLocalDependencies local,
    Duration? timeout,
    void Function()? onRuntimeCreated,
  }) async {
    AppFileLogger.log('network:runtime:create:start');
    AppFileLogger.log('[composition] creating NetworkDependencies');
    final networkFuture =
        _networkFactory?.call(storage: base.storage) ??
        NetworkDependencies.create(
          storage: base.storage,
          identity: base.identity,
          serverHealth: local.ui.settingsController.serverHealth,
          onInitializationStage: _onRuntimeInitializationStage,
          onIdentityInitializationStage: _onIdentityInitializationStage,
        );
    final network = timeout == null
        ? await networkFuture
        : await networkFuture.timeout(
            timeout,
            onTimeout: () {
              throw TimeoutException(
                'NetworkDependencies.create timed out after '
                '${timeout.inSeconds}s',
              );
            },
          );
    AppFileLogger.log('[composition] NetworkDependencies created');
    AppFileLogger.log('network:runtime:create:done');
    AppFileLogger.log('[background_sync_timing] identity_ready');
    onRuntimeCreated?.call();
    return AppDependencies(
      base: base,
      network: network,
      local: local,
      backgroundMessageSync: BackgroundMessageSyncCoordinator(
        pollRelay: network.nodeFacade.pollRelay,
        pollRelayForWake: network.nodeFacade.pollRelayForWake,
      ),
      networkRuntimeState: ValueNotifier(NetworkRuntimeState.initializing),
    );
  }

  /// Builds only the durable runtime required by a headless background wake.
  /// Presentation controllers and app bootstrap side effects are deliberately
  /// excluded; relay routing remains the shared runtime implementation.
  Future<HeadlessAppDependencies> createHeadlessMessageRuntime({
    Duration? timeout,
  }) async {
    final storage = await _headlessStorageFactory();
    await storage.initLightweight().onError((
      Object error,
      StackTrace stack,
    ) async {
      await storage.dispose();
      Error.throwWithStackTrace(error, stack);
    });
    AppFileLogger.log('[background_sync_timing] storage_ready');
    NotificationService.instance.configureStorage(storage);
    await AppFileLogger.configureFromStorage(storage);
    final runtimeFuture = HeadlessMessageRuntime.create(storage: storage)
        .onError((Object error, StackTrace stack) async {
          await storage.dispose();
          Error.throwWithStackTrace(error, stack);
        });
    final runtime = timeout == null
        ? await runtimeFuture
        : await runtimeFuture.timeout(timeout);
    AppFileLogger.log('[background_sync_timing] identity_ready');
    return HeadlessAppDependencies(runtime: runtime);
  }

  Future<AppDependencies> create({Duration? networkTimeout}) async {
    final base = await createBaseDependencies();
    final local = await createLocalDependencies(base);
    return createRuntimeDependencies(
      base: base,
      local: local,
      timeout: networkTimeout,
    );
  }
}
