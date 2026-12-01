// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'ui/widgets/local_media_scope.dart';
import 'features/media/infrastructure/platform_media_playback.dart';
import 'dart:async';
import 'dart:io';

import 'package:background_fetch/background_fetch.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'app/composition/app_composition_root.dart';
import 'app/composition/app_dependencies.dart';
import 'app/composition/app_local_dependencies.dart';
import 'app/composition/network_runtime_state.dart';
import 'app/runtime/runtime_binding.dart';
import 'app/background/background_message_sync_coordinator.dart';
import 'app/background/android_background_fetch_handler.dart';
import 'app/background/android_fcm_background_handler.dart';
import 'app/background/android_call_notification_action_handler.dart';
import 'core/firebase/firebase_service.dart';
import 'core/firebase/firebase_messaging_service.dart';
import 'core/node/node_facade.dart';
import 'core/notification/notification_service.dart';
import 'core/runtime/app_bootstrap_coordinator.dart';
import 'core/runtime/storage_migration_progress.dart';
import 'core/runtime/structured_diagnostic.dart';
import 'ui/widgets/storage_startup_gate.dart';
import 'core/runtime/app_file_logger.dart';
import 'core/runtime/startup_diagnostics.dart';
import 'core/runtime/network_dependencies.dart';
import 'features/calls/platform/ios_callkit_service.dart';
import 'features/calls/platform/android_call_notification_service.dart';
import 'core/runtime/storage_service.dart';
import 'core/platform/ios_storage_execution_guard.dart';
import 'features/chat/infrastructure/chat_database.dart';
import 'core/runtime/server_health_coordinator.dart';
import 'core/runtime/bootstrap_servers_service.dart';
import 'core/runtime/push_servers_service.dart';
import 'core/runtime/relay_servers_service.dart';
import 'core/runtime/runtime_servers_merge_orchestrator.dart';
import 'core/runtime/server_update_callback_registry.dart';
import 'core/runtime/turn_servers_service.dart';
import 'core/turn/turn_server_config.dart';
import 'ui/localization/app_language.dart';
import 'ui/localization/app_strings.dart';
import 'ui/state/app_appearance_controller.dart';
import 'ui/state/app_locale_controller.dart';
import 'ui/theme/app_appearance.dart';
import 'ui/theme/app_scroll_behavior.dart';
import 'ui/theme/app_theme.dart';
import 'ui/ui_shell.dart';

AppDependencies? _globalAppDependencies;

Future<void> _pollRelayAndNotify() async {
  final dependencies = _globalAppDependencies;
  if (dependencies == null) {
    // Cold-start catch-up owns recovery once the foreground graph is attached.
    AppFileLogger.log('[background_fetch] foreground runtime not ready');
    return;
  }
  await dependencies.backgroundMessageSync.requestSync(
    trigger: BackgroundMessageSyncTrigger.manualRetry,
  );
}

@pragma('vm:entry-point')
Future<void> backgroundFetchHeadlessTask(HeadlessEvent event) async {
  await runAndroidBackgroundFetchHeadlessTask(
    taskId: event.taskId,
    timeout: event.timeout,
    finish: BackgroundFetch.finish,
  );
}

@pragma('vm:entry-point')
Future<void> androidCallNotificationActionBackgroundEntrypoint() async {
  WidgetsFlutterBinding.ensureInitialized();
  await runAndroidCallNotificationActionJob();
}

Future<void> main() async {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      if (Platform.isIOS) IosStorageExecutionGuard.enableRunnerBridge();
      LicenseRegistry.addLicense(() async* {
        yield LicenseEntryWithLineBreaks(const [
          'SQLCipher',
        ], await rootBundle.loadString('third_party/sqlcipher/LICENSE'));
        yield LicenseEntryWithLineBreaks(const [
          'OpenSSL',
        ], await rootBundle.loadString('third_party/openssl/LICENSE'));
      });
      StartupDiagnostics.mark('process:start', engineRole: 'foreground');
      StartupDiagnostics.mark('flutter:engine:start', engineRole: 'foreground');
      _configureImageCache();
      FirebaseMessaging.onBackgroundMessage(firebaseBackgroundMessageHandler);
      debugPrint = (String? message, {int? wrapWidth}) {};
      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.presentError(details);
        _reportUnhandledError(
          details.exception,
          DiagnosticCheckpoint.flutterError,
        );
      };
      PlatformDispatcher.instance.onError =
          (Object error, StackTrace stackTrace) {
            _reportUnhandledError(error, DiagnosticCheckpoint.platformError);
            return true;
          };
      runApp(const _BootstrapApp());
      // Diagnostics must not hold the first Flutter frame behind filesystem IO.
      unawaited(
        AppFileLogger.instance.initialize().catchError((Object error) {
          debugPrint('PeerLink diagnostic logger initialization failed');
        }),
      );
    },
    (Object error, StackTrace stackTrace) {
      _reportUnhandledError(error, DiagnosticCheckpoint.zoneError);
    },
  );
}

void _configureImageCache() {
  final cache = PaintingBinding.instance.imageCache;
  cache.maximumSize = 180;
  cache.maximumSizeBytes = 64 * 1024 * 1024;
}

void _reportUnhandledError(Object error, DiagnosticCheckpoint checkpoint) {
  AppFileLogger.newContext.reportUnhandledFailure(error, checkpoint);
}

class _BootstrapApp extends StatefulWidget {
  const _BootstrapApp();

  @override
  State<_BootstrapApp> createState() => _BootstrapAppState();
}

class _BootstrapAppState extends State<_BootstrapApp>
    with WidgetsBindingObserver {
  static const _fcmInitTimeout = Duration(seconds: 12);
  late final AppCompositionRoot _compositionRoot = AppCompositionRoot(
    onMigrationProgress: (progress) {
      if (mounted) setState(() => _migrationProgress = progress);
    },
    onIdentityInitializationStage: (stage) {
      if (mounted) {
        setState(() {
          final language =
              _baseDependencies?.localeController.current ?? AppLanguage.ru;
          _bootstrapStage =
              '${AppStrings(language).launchNetwork} identity.${stage.name}';
        });
      }
    },
    onRuntimeInitializationStage: (stage) {
      if (mounted) {
        setState(() {
          final language =
              _baseDependencies?.localeController.current ?? AppLanguage.ru;
          _bootstrapStage =
              '${AppStrings(language).launchNetwork} ${stage.name}';
        });
      }
    },
  );
  AppBaseDependencies? _baseDependencies;
  AppLocalDependencies? _localDependencies;
  AppDependencies? _appDependencies;
  final RuntimeBinding _runtimeBinding = RuntimeBinding();
  FirebaseMessagingService? _firebaseMessagingService;
  IosCallkitService? _iosCallkitService;
  static const AndroidCallNotificationService _androidCallNotifications =
      AndroidCallNotificationService();
  bool _androidForegroundMessagingRuntimeLease = false;
  StreamSubscription<String>? _fcmTokenSubscription;
  StreamSubscription<List<ConnectivityResult>>?
  _networkConnectivitySubscription;
  StreamSubscription<List<ConnectivityResult>>? _localConnectivitySubscription;
  bool _networkRuntimeStarted = false;
  Timer? _networkRetryTimer;
  int _networkRetryAttempts = 0;
  String? _registeredRelayFcmToken;
  Object? _bootstrapError;
  StorageMigrationProgress? _migrationProgress;
  bool _bootstrapRunning = false;
  bool _runnerForeground = true;
  String _bootstrapStage = const AppStrings(AppLanguage.ru).launchPreparing;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null) didChangeAppLifecycleState(lifecycle);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      StartupDiagnostics.mark('first_frame', engineRole: 'foreground');
      unawaited(_bootstrap());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.isIOS) return;
    final foreground = state == AppLifecycleState.resumed;
    if (_runnerForeground == foreground) return;
    _runnerForeground = foreground;
    _appDependencies?.nodeFacade.setRunnerForeground(foreground);
    unawaited(
      ChatDatabaseService.setCloseWhenIdle(!foreground).catchError((
        Object error,
        StackTrace stack,
      ) {
        AppFileLogger.log(
          '[storage] chat quiescence failed',
          error: error,
          stackTrace: stack,
        );
      }),
    );
  }

  @override
  void didHaveMemoryPressure() {
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
    AppFileLogger.log('[main] image cache cleared on memory pressure');
  }

  Future<void> _bootstrap() async {
    if (_bootstrapRunning) return;
    _bootstrapRunning = true;
    try {
      AppFileLogger.log('[main] bootstrap started');

      if (mounted) {
        setState(() {
          _bootstrapStage = const AppStrings(AppLanguage.ru).launchStorage;
        });
      }
      final baseDependencies = await _compositionRoot.createBaseDependencies();
      if (!mounted) {
        await baseDependencies.dispose();
        return;
      }
      final localeController = baseDependencies.localeController;
      _baseDependencies = baseDependencies;
      _localDependencies = await _compositionRoot.createLocalDependencies(
        baseDependencies,
      );
      StartupDiagnostics.mark('local_state:ready', engineRole: 'foreground');
      if (!mounted) {
        await _localDependencies?.dispose();
        await baseDependencies.dispose();
        _localDependencies = null;
        _baseDependencies = null;
        return;
      }
      setState(() {
        _bootstrapStage = AppStrings(localeController.current).launchUi;
      });
      StartupDiagnostics.mark('local_ui:ready', engineRole: 'foreground');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        unawaited(_restoreLocalAvatarCache(_localDependencies!));
      });
      _startNetworkRuntimeAfterFirstInteractive(baseDependencies);
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] local bootstrap failed error=$error',
        stackTrace: stackTrace,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _bootstrapError = error;
      });
    } finally {
      _bootstrapRunning = false;
    }
  }

  Future<void> _restoreLocalAvatarCache(AppLocalDependencies local) async {
    try {
      await local.avatars.restoreMissingCachedAvatars();
      StartupDiagnostics.mark('avatar_local:ready', engineRole: 'foreground');
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] local avatar recovery failed error=$error',
        stackTrace: stackTrace,
      );
    }
  }

  void _startNetworkRuntimeAfterFirstInteractive(
    AppBaseDependencies baseDependencies,
  ) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      StartupDiagnostics.mark('first_interactive', engineRole: 'foreground');
      unawaited(_startNetworkRuntimeWhenOnline(baseDependencies));
    });
  }

  Future<void> _startNetworkRuntimeWhenOnline(
    AppBaseDependencies baseDependencies,
  ) async {
    if (!mounted || _networkRuntimeStarted) {
      return;
    }
    try {
      _localConnectivitySubscription ??= Connectivity().onConnectivityChanged
          .listen((results) {
            if (results.any((result) => result != ConnectivityResult.none)) {
              _networkRetryAttempts = 0;
              unawaited(_startNetworkRuntimeWhenOnline(baseDependencies));
            } else {
              _runtimeBinding.markOffline();
            }
          });
      final connectivity = await Connectivity().checkConnectivity();
      final online = connectivity.any(
        (result) => result != ConnectivityResult.none,
      );
      if (!online) {
        AppFileLogger.log('[main] network runtime deferred: offline');
        _runtimeBinding.markOffline();
        return;
      }
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] connectivity check failed; runtime remains deferred error=$error',
        stackTrace: stackTrace,
      );
      return;
    }
    if (!mounted || _networkRuntimeStarted) {
      return;
    }
    _networkRuntimeStarted = true;
    await _createNetworkRuntime(baseDependencies);
  }

  Future<void> _createNetworkRuntime(
    AppBaseDependencies baseDependencies,
  ) async {
    if (!await _acquireAndroidForegroundMessagingRuntimeLease()) {
      AppFileLogger.log(
        '[main] network runtime deferred: call-decline fallback owns messaging',
      );
      _networkRuntimeStarted = false;
      _networkRetryTimer?.cancel();
      _networkRetryTimer = Timer(const Duration(seconds: 2), () {
        unawaited(_startNetworkRuntimeWhenOnline(baseDependencies));
      });
      return;
    }
    try {
      final storage = baseDependencies.storage;
      final localeController = baseDependencies.localeController;
      final appDependencies = await _runtimeBinding.createAndBind(
        () => _compositionRoot.createRuntimeDependencies(
          base: baseDependencies,
          local: _localDependencies!,
        ),
      );
      final deps = appDependencies.network;
      _globalAppDependencies = appDependencies;
      StartupDiagnostics.mark('network_runtime:done', engineRole: 'foreground');
      AppFileLogger.log('[background_sync_timing] bootstrap_ready');
      ServerUpdateCallbackRegistry.onServersUpdate = (update) async {
        await _applyPushServersToRuntime(
          facade: deps.nodeFacade,
          storage: storage,
          bootstrap: update.bootstrap,
          relay: update.relay,
          push: update.push,
          turn: update.turn,
          priorityBootstrap: update.priorityBootstrap,
          priorityRelay: update.priorityRelay,
          priorityPush: update.priorityPush,
          priorityTurn: update.priorityTurn,
        );
      };
      FirebaseMessagingService.onAccountMembershipUpdateFromPush = (payload) {
        return deps.nodeFacade.applyAccountMembershipUpdate(
          incoming: payload.accountIdentity,
          actorDeviceId: payload.actorDeviceId,
          action: payload.action,
          affectedDeviceIds: payload.affectedDeviceIds,
          updatedAtMs: payload.updatedAtMs,
          signature: payload.signature,
        );
      };
      AppFileLogger.log('ui:ready');
      StartupDiagnostics.mark('ui:ready', engineRole: 'foreground');
      if (!mounted) {
        await appDependencies.dispose();
        await _releaseAndroidForegroundMessagingRuntimeLease();
        return;
      }
      setState(() {
        _appDependencies = appDependencies;
        _bootstrapStage = AppStrings(localeController.current).launchUi;
      });
      await _localConnectivitySubscription?.cancel();
      _localConnectivitySubscription = null;
      _networkRetryTimer?.cancel();
      StartupDiagnostics.mark(
        'network_capabilities:bind',
        engineRole: 'foreground',
      );
      // Local UI is already interactive; delivery must not await optional FCM
      // or server-health initialization. Reuse the attached messaging owner.
      if (Platform.isIOS) {
        deps.nodeFacade.setRunnerForeground(_runnerForeground);
      }
      await deps.nodeFacade.configureRelayServers(_storedRelayServers(storage));
      try {
        await appDependencies.backgroundMessageSync.requestSync(
          trigger: BackgroundMessageSyncTrigger.coldStart,
        );
      } on TimeoutException {
        AppFileLogger.log(
          '[main] cold-start catch-up deadline; runtime retained',
        );
      }
      unawaited(_startOptionalNetworkStartup(storage: storage, deps: deps));
    } catch (error, stackTrace) {
      await _releaseAndroidForegroundMessagingRuntimeLease();
      AppFileLogger.log(
        '[main] network runtime failed error=$error',
        stackTrace: stackTrace,
      );
      if (!mounted) {
        return;
      }
      _networkRuntimeStarted = false;
      _runtimeBinding.markDegraded();
      if (_networkRetryAttempts < 3) {
        final delay = Duration(seconds: 2 << _networkRetryAttempts++);
        _networkRetryTimer?.cancel();
        _networkRetryTimer = Timer(delay, () {
          unawaited(_startNetworkRuntimeWhenOnline(baseDependencies));
        });
      }
    }
  }

  /// All work here is optional: local identity, storage and UI are ready first.
  Future<void> _startOptionalNetworkStartup({
    required StorageService storage,
    required NetworkDependencies deps,
  }) async {
    final appDependencies = _appDependencies;
    if (appDependencies == null) return;
    appDependencies.networkRuntimeState.value =
        NetworkRuntimeState.initializing;
    unawaited(_observeNetworkRuntimeState(appDependencies));
    try {
      StartupDiagnostics.mark('firebase:start', engineRole: 'foreground');
      AppFileLogger.log('firebase:init:start');
      final firebaseReady = await FirebaseService().initialize();
      AppFileLogger.log('firebase:init:done');
      StartupDiagnostics.mark('firebase:ready', engineRole: 'foreground');
      if (firebaseReady && _shouldInitializeFcm()) {
        await _initializeOptionalFcm(storage);
      }
      unawaited(NotificationService.instance.init());
      final iosCallkitService = IosCallkitService.instance;
      _iosCallkitService = iosCallkitService;
      unawaited(
        iosCallkitService.initialize(
          deps.nodeFacade,
          storage: storage,
          displayNames: appDependencies.local.ui.peerDisplayNames,
          onPushPayload: (payload, {required source}) async {
            RuntimeServersMergeOrchestrator(
              settings: storage.getSettings(),
            ).scheduleIfPresent(
              payload,
              source: source,
              logName: 'callkit',
              logPrefix: '[callkit][servers]',
            );
          },
        ),
      );
      await _postBootstrap(storage, deps);
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] optional network startup failed error=$error',
        stackTrace: stackTrace,
      );
      appDependencies.networkRuntimeState.value = NetworkRuntimeState.degraded;
    }
  }

  Future<void> _observeNetworkRuntimeState(AppDependencies dependencies) async {
    Future<void> update(List<ConnectivityResult> results) async {
      final online = results.any((result) => result != ConnectivityResult.none);
      dependencies.networkRuntimeState.value = online
          ? NetworkRuntimeState.online
          : NetworkRuntimeState.offline;
    }

    try {
      await update(await Connectivity().checkConnectivity());
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] network state check failed error=$error',
        stackTrace: stackTrace,
      );
      dependencies.networkRuntimeState.value = NetworkRuntimeState.degraded;
    }
    await _networkConnectivitySubscription?.cancel();
    _networkConnectivitySubscription = Connectivity().onConnectivityChanged
        .listen((results) {
          final online = results.any(
            (result) => result != ConnectivityResult.none,
          );
          dependencies.networkRuntimeState.value = online
              ? NetworkRuntimeState.retrying
              : NetworkRuntimeState.offline;
          if (online) {
            unawaited(
              Future<void>.delayed(Duration.zero, () {
                if (mounted) {
                  dependencies.networkRuntimeState.value =
                      NetworkRuntimeState.online;
                }
              }),
            );
          }
        });
  }

  Future<void> _initializeOptionalFcm(StorageService storage) async {
    try {
      StartupDiagnostics.mark('fcm:start', engineRole: 'foreground');
      final firebaseMessagingService = FirebaseMessagingService(
        storage: storage,
      );
      _firebaseMessagingService = firebaseMessagingService;
      await firebaseMessagingService.initialize().timeout(_fcmInitTimeout);
      StartupDiagnostics.mark('fcm:ready', engineRole: 'foreground');
      await _fcmTokenSubscription?.cancel();
      _fcmTokenSubscription = firebaseMessagingService.tokenStream.listen((
        token,
      ) {
        final facade =
            _appDependencies?.nodeFacade ?? _globalAppDependencies?.nodeFacade;
        if (facade != null) {
          unawaited(
            _syncFcmTokenWithRuntime(
              facade,
              token,
              previousToken: _registeredRelayFcmToken,
            ),
          );
        }
      });
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] FCM initialization skipped error=$error',
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _syncFcmTokenWithRuntime(
    NodeFacade facade,
    String? token, {
    String? previousToken,
  }) async {
    final normalizedToken = token?.trim();
    final normalizedPrevious = previousToken?.trim();
    AppFileLogger.log(
      '[main] syncFcmToken start hasToken=${normalizedToken != null && normalizedToken.isNotEmpty} '
      'hasPrevious=${normalizedPrevious != null && normalizedPrevious.isNotEmpty}',
    );

    try {
      await facade.updateFcmToken(normalizedToken);
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] updateFcmToken failed error=$error',
        stackTrace: stackTrace,
      );
    }

    if (normalizedPrevious != null &&
        normalizedPrevious.isNotEmpty &&
        normalizedPrevious != normalizedToken) {
      try {
        await facade.unregisterPushDeviceToken(normalizedPrevious);
      } catch (error, stackTrace) {
        AppFileLogger.log(
          '[main] unregisterPushDeviceToken failed error=$error',
          stackTrace: stackTrace,
        );
      }
    }

    if (normalizedToken == null || normalizedToken.isEmpty) {
      AppFileLogger.log('[main] syncFcmToken skip register: empty token');
      _registeredRelayFcmToken = null;
      return;
    }

    try {
      await facade.syncPushDeviceState(
        reason: 'push_token_register',
        forceRegister: true,
        forcePolicy: true,
      );
      _registeredRelayFcmToken = normalizedToken;
      AppFileLogger.log('[main] registerPushDeviceToken success');
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] registerPushDeviceToken failed error=$error',
        stackTrace: stackTrace,
      );
    }
  }

  Future<bool> _acquireAndroidForegroundMessagingRuntimeLease() async {
    if (defaultTargetPlatform != TargetPlatform.android ||
        _androidForegroundMessagingRuntimeLease) {
      return true;
    }
    try {
      final acquired = await _androidCallNotifications
          .acquireForegroundMessagingRuntimeLease();
      _androidForegroundMessagingRuntimeLease = acquired;
      return acquired;
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] foreground messaging runtime lease acquire failed',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<void> _releaseAndroidForegroundMessagingRuntimeLease() async {
    if (!_androidForegroundMessagingRuntimeLease) return;
    _androidForegroundMessagingRuntimeLease = false;
    try {
      await _androidCallNotifications.releaseForegroundMessagingRuntimeLease();
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] foreground messaging runtime lease release failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _disposeBoundRuntime(AppDependencies appDependencies) async {
    try {
      await appDependencies.dispose();
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] foreground runtime dispose failed',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      await _releaseAndroidForegroundMessagingRuntimeLease();
    }
  }

  Future<void> _retryBootstrap() async {
    if (!mounted || _bootstrapRunning) {
      return;
    }
    _bootstrapRunning = true;
    final local = _localDependencies;
    final base = _baseDependencies;
    _localDependencies = null;
    _baseDependencies = null;
    setState(() {
      _bootstrapError = null;
      _appDependencies = null;
      _migrationProgress = null;
    });
    try {
      if (local != null) await local.dispose();
      if (base != null) await base.dispose();
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] bootstrap retry cleanup failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) setState(() => _bootstrapError = error);
      return;
    } finally {
      _bootstrapRunning = false;
    }
    if (!mounted) return;
    await _bootstrap();
  }

  @override
  void dispose() {
    StartupDiagnostics.mark('process:exit', engineRole: 'foreground');
    _networkRetryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    final fcmSub = _fcmTokenSubscription;
    if (fcmSub != null) {
      unawaited(fcmSub.cancel());
    }
    final connectivitySub = _networkConnectivitySubscription;
    if (connectivitySub != null) {
      unawaited(connectivitySub.cancel());
    }
    final localConnectivitySub = _localConnectivitySubscription;
    if (localConnectivitySub != null) {
      unawaited(localConnectivitySub.cancel());
    }
    final iosCallkitService = _iosCallkitService;
    if (iosCallkitService != null) {
      unawaited(iosCallkitService.dispose());
    }
    final messaging = _firebaseMessagingService;
    if (messaging != null) {
      unawaited(messaging.dispose());
    }
    final appDependencies = _appDependencies;
    final baseDependencies = _baseDependencies;
    if (appDependencies != null) {
      unawaited(_disposeBoundRuntime(appDependencies));
    } else if (baseDependencies != null) {
      unawaited(_releaseAndroidForegroundMessagingRuntimeLease());
      final local = _localDependencies;
      if (local != null) unawaited(local.dispose());
      unawaited(baseDependencies.dispose());
    }
    _runtimeBinding.dispose();
    super.dispose();
  }

  Future<void> _postBootstrap(
    StorageService storage,
    NetworkDependencies deps,
  ) async {
    try {
      AppFileLogger.log('[main] postBootstrap:start');
      AppFileLogger.log('bootstrap:init:start');
      await _appDependencies!.ui.settingsController.attachNetwork();
      await _applyServersFromStorageToRuntime(
        facade: deps.nodeFacade,
        storage: storage,
      );
      AppFileLogger.log('bootstrap:init:done');
      final appDependencies = _appDependencies;
      if (!mounted || appDependencies == null) {
        return;
      }
      final coordinator = AppBootstrapCoordinator(storage: storage, deps: deps);
      await coordinator.postBootstrap(
        configureBackgroundFetch: _configureBackgroundFetch,
      );
      AppFileLogger.log('[main] postBootstrap:done');
      if (!mounted) {
        return;
      }
      setState(() {
        _bootstrapStage = AppStrings(
          _baseDependencies?.localeController.current ?? AppLanguage.ru,
        ).launchDone;
      });
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[main] postBootstrap failed error=$error',
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final baseDependencies = _baseDependencies;
    final storage = baseDependencies?.storage;
    final appearanceController = baseDependencies?.appearanceController;
    final localeController = baseDependencies?.localeController;
    AppFileLogger.log(
      '[main] build runtimeBound=${_runtimeBinding.isBound} storageReady=${storage != null} stage=$_bootstrapStage',
    );
    if (appearanceController == null || localeController == null) {
      return MaterialApp(
        title: 'PeerLink X',
        debugShowCheckedModeBanner: false,
        scrollBehavior: const AppScrollBehavior(),
        locale: AppLanguage.ru.locale,
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: const [
          AppStrings.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        theme: AppTheme.light(AppAppearance.icon1),
        home: Builder(
          builder: (context) => _buildHome(
            storage,
            appearanceController,
            localeController,
            AppStrings.of(context),
          ),
        ),
      );
    }
    return AnimatedBuilder(
      animation: appearanceController,
      builder: (context, child) {
        return AnimatedBuilder(
          animation: localeController,
          builder: (context, child) {
            return MaterialApp(
              builder: (context, child) => storage == null
                  ? child!
                  : LocalMediaScope(
                      access: storage,
                      picker: baseDependencies?.mediaPicker,
                      playback: const PlatformMediaPlayback(),
                      child: child!,
                    ),
              title: 'PeerLink X',
              debugShowCheckedModeBanner: false,
              scrollBehavior: const AppScrollBehavior(),
              locale: localeController.current.locale,
              supportedLocales: AppStrings.supportedLocales,
              localizationsDelegates: const [
                AppStrings.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: AppTheme.light(appearanceController.current),
              home: Builder(
                builder: (context) => _buildHome(
                  storage,
                  appearanceController,
                  localeController,
                  AppStrings.of(context),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildHome(
    StorageService? storage,
    AppAppearanceController? appearanceController,
    AppLocaleController? localeController,
    AppStrings strings,
  ) {
    final baseDependencies = _baseDependencies;
    final localDependencies = _localDependencies;
    return StorageStartupGate(
      progress: _migrationProgress,
      failed: _bootstrapError != null,
      diagnostic: _bootstrapError is DiagnosticOperationFailure
          ? (_bootstrapError as DiagnosticOperationFailure).diagnosticDetails
          : null,
      ready: baseDependencies != null && localDependencies != null,
      onRetry: () => unawaited(_retryBootstrap()),
      readyBuilder: (_) => UiShell(
        base: baseDependencies!,
        local: localDependencies!,
        runtime: _runtimeBinding,
      ),
      waitingBuilder: (_) => _buildBootstrapWaiting(strings),
    );
  }

  Widget _buildBootstrapWaiting(AppStrings strings) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_bootstrapError == null) ...[
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  Text(strings.launchingPeerLink),
                  const SizedBox(height: 8),
                  Text(_bootstrapStage, textAlign: TextAlign.center),
                ] else ...[
                  const Icon(Icons.error_outline, size: 44),
                  const SizedBox(height: 16),
                  Text(
                    strings.launchError(_bootstrapError!),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  ElevatedButton(
                    onPressed: () {
                      unawaited(_retryBootstrap());
                    },
                    child: Text(strings.retry),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

List<String> _storedRelayServers(StorageService storage) =>
    (storage.getSettings().get('relay_servers') as List? ?? const <dynamic>[])
        .map((item) => RelayServersService.normalizeEndpoint(item.toString()))
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false);

Future<void> _applyServersFromStorageToRuntime({
  required NodeFacade facade,
  required StorageService storage,
}) async {
  final settings = storage.getSettings();
  final bootstrap =
      (settings.get('bootstrap_servers') as List? ?? const <dynamic>[])
          .map(
            (item) =>
                BootstrapServersService.normalizeEndpoint(item.toString()),
          )
          .where((item) => item.isNotEmpty)
          .toSet()
          .toList(growable: false);
  final relay = _storedRelayServers(storage);
  final push = PushServersService.extractActiveEndpointsFromStorage(
    settings.get('push_servers'),
  );
  final turn = (settings.get('turn_servers') as List? ?? const <dynamic>[])
      .whereType<Map>()
      .map((item) => TurnServerConfig.fromJson(Map<String, dynamic>.from(item)))
      .map((item) {
        final normalizedUrl = TurnServersService.normalizeTurnsEndpoint(
          item.url,
        );
        if (normalizedUrl == null || normalizedUrl.isEmpty) {
          return null;
        }
        return item.copyWith(
          url: normalizedUrl,
          username: item.username.trim().isEmpty
              ? 'peerlink'
              : item.username.trim(),
          password: item.password.isEmpty ? 'peerlink' : item.password,
        );
      })
      .whereType<TurnServerConfig>()
      .toList(growable: false);
  AppFileLogger.log(
    '[main][servers] reconcile from storage bootstrap=${bootstrap.length} relay=${relay.length} push=${push.length} turn=${turn.length}',
  );
  await _applyPushServersToRuntime(
    facade: facade,
    storage: storage,
    bootstrap: bootstrap,
    relay: relay,
    push: push,
    turn: turn,
    priorityBootstrap: const <String>[],
    priorityRelay: const <String>[],
    priorityPush: const <String>[],
    priorityTurn: const <TurnServerConfig>[],
    syncPushState: false,
  );
}

Future<void> _applyPushServersToRuntime({
  required NodeFacade facade,
  required StorageService storage,
  required List<String> bootstrap,
  required List<String> relay,
  required List<String> push,
  required List<TurnServerConfig> turn,
  required List<String> priorityBootstrap,
  required List<String> priorityRelay,
  required List<String> priorityPush,
  required List<TurnServerConfig> priorityTurn,
  bool syncPushState = true,
}) async {
  if (bootstrap.isEmpty &&
      relay.isEmpty &&
      push.isEmpty &&
      turn.isEmpty &&
      priorityBootstrap.isEmpty &&
      priorityRelay.isEmpty &&
      priorityPush.isEmpty &&
      priorityTurn.isEmpty) {
    AppFileLogger.log('[main][servers] apply skipped: empty update');
    return;
  }
  AppFileLogger.log(
    '[main][servers] apply start bootstrap=${bootstrap.length} relay=${relay.length} push=${push.length} turn=${turn.length}',
  );
  final health = ServerHealthCoordinator(facade: facade, storage: storage);
  await health.initialize();
  if (bootstrap.isNotEmpty) {
    await health.bootstrap.merge(bootstrap);
  }
  if (relay.isNotEmpty) {
    await health.relay.merge(relay);
  }
  if (priorityRelay.isNotEmpty) {
    await health.relay.merge(priorityRelay);
  }
  if (push.isNotEmpty) {
    await health.push.merge(push);
  }
  if (priorityPush.isNotEmpty) {
    await health.push.merge(priorityPush);
  }
  if (syncPushState && (push.isNotEmpty || priorityPush.isNotEmpty)) {
    unawaited(
      facade
          .syncPushDeviceState(
            reason: 'servers_apply_push',
            forceRegister: true,
            forcePolicy: true,
          )
          .catchError((Object error, StackTrace stackTrace) {
            AppFileLogger.log(
              '[main][servers] push register/policy sync failed error=$error',
              stackTrace: stackTrace,
            );
          }),
    );
  }
  if (turn.isNotEmpty) {
    await health.turn.merge(turn);
  }
  if (priorityBootstrap.isNotEmpty) {
    for (final endpoint in priorityBootstrap.reversed) {
      await health.bootstrap.putFirst(endpoint);
    }
  }
  if (priorityTurn.isNotEmpty) {
    await health.turn.putFirstMany(priorityTurn);
  }
  unawaited(
    health.refreshAll().catchError((Object error, StackTrace stackTrace) {
      AppFileLogger.log(
        '[main][servers] background refresh failed error=$error',
        stackTrace: stackTrace,
      );
    }),
  );
  AppFileLogger.log('[main][servers] apply done; refresh scheduled');
}

bool _shouldInitializeFcm() {
  return true;
}

Future<void> _configureBackgroundFetch() async {
  await AppBootstrapCoordinator.configureBackgroundFetch(
    onFetch: _pollRelayAndNotify,
    onHeadlessTask: backgroundFetchHeadlessTask,
  );
}
