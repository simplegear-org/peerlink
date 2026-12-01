// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/foundation.dart';
import 'package:peerlink/app/background/background_message_sync_coordinator.dart';
import 'package:peerlink/core/node/node_facade.dart';
import 'package:peerlink/core/runtime/network_dependencies.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/ui/state/app_appearance_controller.dart';
import 'package:peerlink/ui/state/app_locale_controller.dart';

import 'app_ui_dependencies.dart';
import 'app_local_dependencies.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'headless_message_runtime.dart';
import 'network_runtime_state.dart';
import '../../features/media/application/media_picker_access.dart';

class AppBaseDependencies {
  AppBaseDependencies({
    required this.storage,
    required this.appearanceController,
    required this.localeController,
    required this.identity,
    this.mediaPicker,
  });

  final IdentityService identity;
  final MediaPickerAccess? mediaPicker;
  final StorageService storage;
  final AppAppearanceController appearanceController;
  final AppLocaleController localeController;

  Future<void> dispose() async {
    appearanceController.dispose();
    localeController.dispose();
    await storage.dispose();
  }
}

class AppDependencies {
  ({int operations, bool open}) chatStorageActivity() => (
    operations: ChatDatabaseService.activeOperationCount,
    open: ChatDatabaseService.hasOpenConnection,
  );
  AppDependencies({
    required this.base,
    required this.network,
    required this.local,
    required this.backgroundMessageSync,
    required this.networkRuntimeState,
  });

  final AppBaseDependencies base;
  final NetworkDependencies network;
  final AppLocalDependencies local;
  AppUiDependencies get ui => local.ui;
  final BackgroundMessageSyncCoordinator backgroundMessageSync;
  final ValueNotifier<NetworkRuntimeState> networkRuntimeState;

  StorageService get storage => base.storage;
  AppAppearanceController get appearanceController => base.appearanceController;
  AppLocaleController get localeController => base.localeController;
  NodeFacade get nodeFacade => network.nodeFacade;

  Future<bool> declineIncomingCallNotification({
    required String peerId,
    required String callId,
  }) => network.declineIncomingCallNotification(peerId: peerId, callId: callId);

  Future<void> dispose() async {
    await backgroundMessageSync.dispose();
    await local.dispose();
    await network.dispose();
    networkRuntimeState.dispose();
    await base.dispose();
  }
}

/// Isolate-local dependencies for background delivery. It intentionally has
/// no presentation shell and must not be retained by the foreground app.
class HeadlessAppDependencies {
  HeadlessAppDependencies({required this.runtime});

  final HeadlessMessageRuntime runtime;
  BackgroundMessageSyncCoordinator get backgroundMessageSync =>
      runtime.backgroundMessageSync;

  Future<void> dispose() =>
      runtime.dispose().whenComplete(runtime.storage.dispose);
}
