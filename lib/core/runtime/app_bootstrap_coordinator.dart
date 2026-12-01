// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io' show Platform;

import 'package:background_fetch/background_fetch.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_file_logger.dart';
import 'startup_diagnostics.dart';
import 'contacts_repository.dart';
import 'network_dependencies.dart';
import 'server_health_coordinator.dart';
import 'storage_service.dart';

class AppBootstrapCoordinator {
  final StorageService storage;
  final NetworkDependencies deps;

  AppBootstrapCoordinator({required this.storage, required this.deps});

  Future<void> postBootstrap({
    required Future<void> Function() configureBackgroundFetch,
  }) async {
    await ServerHealthCoordinator(
      facade: deps.nodeFacade,
      storage: storage,
    ).initialize();
    final relayServers = deps.nodeFacade.relayServers;
    if (relayServers.isEmpty) {
      AppFileLogger.log('[background_fetch] skipped relay disabled servers=0');
    } else {
      await configureBackgroundFetch();
    }
    _disableAutoConnectContacts();
  }

  static Future<void> configureBackgroundFetch({
    required Future<void> Function() onFetch,
    required Future<void> Function(HeadlessEvent event) onHeadlessTask,
  }) async {
    try {
      StartupDiagnostics.mark(
        'background_fetch:register:start',
        engineRole: 'foreground',
      );
      final status = await BackgroundFetch.status;
      if (status != BackgroundFetch.STATUS_AVAILABLE) {
        AppFileLogger.log('[background_fetch] unavailable status=$status');
        return;
      }

      await BackgroundFetch.configure(
        BackgroundFetchConfig(
          minimumFetchInterval: 15,
          stopOnTerminate: false,
          enableHeadless: true,
          requiresBatteryNotLow: false,
          requiresCharging: false,
          requiresStorageNotLow: false,
          requiresDeviceIdle: false,
          requiredNetworkType: NetworkType.ANY,
        ),
        (String taskId) async {
          AppFileLogger.log('[background_fetch] onFetch task=$taskId');
          try {
            await onFetch();
          } catch (e) {
            AppFileLogger.log('[background_fetch] onFetch pollRelay error=$e');
          }
          BackgroundFetch.finish(taskId);
        },
        (String taskId) async {
          AppFileLogger.log('[background_fetch] timeout task=$taskId');
          BackgroundFetch.finish(taskId);
        },
      );

      if (!kIsWeb && Platform.isAndroid) {
        BackgroundFetch.registerHeadlessTask(onHeadlessTask);
      }
      StartupDiagnostics.mark(
        'background_fetch:register:done',
        engineRole: 'foreground',
      );
    } on PlatformException catch (error, stackTrace) {
      AppFileLogger.log(
        '[background_fetch] configure skipped error=$error',
        stackTrace: stackTrace,
      );
    } catch (error, stackTrace) {
      AppFileLogger.log(
        '[background_fetch] unexpected configure error=$error',
        stackTrace: stackTrace,
      );
    }
  }

  void _disableAutoConnectContacts() {
    final contactCount = ContactsRepository(storage: storage).count();
    AppFileLogger.log(
      '[main] autoConnectContacts disabled contacts=$contactCount',
    );
  }
}
