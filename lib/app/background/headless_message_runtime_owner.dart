// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:peerlink/app/composition/headless_message_runtime.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/notification/notification_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

typedef HeadlessMessageRuntimeFactory =
    Future<HeadlessMessageRuntime> Function(StorageService storage);
typedef HeadlessStorageServiceFactory = StorageService Function();

// The shared mutable owner is limited to platform background callbacks in one
// isolate. It is never exposed to, or shared with, the foreground runtime.
final backgroundHeadlessMessageRuntimeOwner = HeadlessMessageRuntimeOwner();

/// Keeps the minimal background graph alive for a bounded Android FCM window.
///
/// One instance is owned by the platform callback seam in its background
/// isolate. It is deliberately not shared with the foreground isolate.
class HeadlessMessageRuntimeOwner {
  HeadlessMessageRuntimeOwner({
    HeadlessStorageServiceFactory? storageFactory,
    HeadlessMessageRuntimeFactory? runtimeFactory,
    this.idleTimeout = const Duration(seconds: 30),
  }) : _storageFactory = storageFactory ?? StorageService.new,
       _runtimeFactory =
           runtimeFactory ??
           ((storage) => HeadlessMessageRuntime.create(storage: storage));

  final HeadlessStorageServiceFactory _storageFactory;
  final HeadlessMessageRuntimeFactory _runtimeFactory;
  final Duration idleTimeout;

  Future<StorageService>? _storageFuture;
  Future<HeadlessMessageRuntime>? _runtimeFuture;
  Future<void>? _disposeFuture;
  Timer? _idleDisposal;
  int _activeUses = 0;
  bool _disposeWhenIdleRequested = false;
  final _fetchTasks = <String, InboundCancellation>{};

  InboundCancellation? beginFetchTask(String taskId) {
    if (_fetchTasks.containsKey(taskId)) return null;
    return _fetchTasks[taskId] = InboundCancellation();
  }

  void expireFetchTask(String taskId) {
    _fetchTasks[taskId]?.cancel(DiagnosticReason.backgroundNativeExpiration);
  }

  bool finishFetchTask(String taskId, InboundCancellation cancellation) {
    _fetchTasks.remove(taskId);
    return !cancellation.isCancelled;
  }

  /// A call wake-up needs policy/storage and a native renderer, not messaging.
  Future<T> useStorage<T>(
    Future<T> Function(StorageService storage) action,
  ) async {
    _idleDisposal?.cancel();
    _idleDisposal = null;
    _activeUses += 1;
    try {
      await _disposeFuture;
      InboundExecution.current?.check();
      return await action(await _prepareStorage());
    } finally {
      _activeUses -= 1;
      if (_activeUses == 0) {
        if (_disposeWhenIdleRequested) {
          _disposeWhenIdleRequested = false;
          await dispose();
        } else {
          _scheduleIdleDisposal();
        }
      }
    }
  }

  Future<StorageService> _prepareStorage() => _storageFuture ??=
      () async {
        final storage = _storageFactory();
        try {
          await storage.initLightweight();
          return storage;
        } catch (_) {
          await storage.dispose();
          rethrow;
        }
      }().catchError((Object error) {
        _storageFuture = null;
        throw error;
      });

  /// Runs [action] with the isolate-scoped graph and releases its lease.
  ///
  /// Concurrent callbacks reuse the same creation future. Disposal starts only
  /// after the final active callback completes and the idle window elapses.
  Future<T> use<T>(
    Future<T> Function(HeadlessMessageRuntime runtime) action,
  ) async {
    _idleDisposal?.cancel();
    _idleDisposal = null;
    _activeUses += 1;
    try {
      final disposing = _disposeFuture;
      if (disposing != null) {
        await disposing;
      }
      InboundExecution.current?.check();
      final creation = _runtimeFuture ??= _createRuntime();
      late HeadlessMessageRuntime runtime;
      try {
        runtime = await creation;
      } catch (_) {
        if (identical(_runtimeFuture, creation)) {
          _runtimeFuture = null;
        }
        rethrow;
      }
      InboundExecution.current?.check();
      return await action(runtime);
    } finally {
      _activeUses -= 1;
      if (_activeUses == 0) {
        if (_disposeWhenIdleRequested) {
          _disposeWhenIdleRequested = false;
          await dispose();
        } else {
          _scheduleIdleDisposal();
        }
      }
    }
  }

  Future<void> dispose() async {
    _idleDisposal?.cancel();
    _idleDisposal = null;
    final currentDisposal = _disposeFuture;
    if (currentDisposal != null) {
      return currentDisposal;
    }
    final runtimeFuture = _runtimeFuture;
    final storageFuture = _storageFuture;
    _runtimeFuture = null;
    _storageFuture = null;
    if (runtimeFuture != null || storageFuture != null) {
      final disposal = () async {
        try {
          if (runtimeFuture != null) await _disposeRuntime(runtimeFuture);
        } finally {
          if (storageFuture != null) await (await storageFuture).dispose();
        }
      }();
      _disposeFuture = disposal;
      try {
        await disposal;
      } finally {
        _disposeFuture = null;
      }
    }
  }

  /// Releases the graph only when no platform callback currently holds it.
  /// A timeout callback must never tear down another active background lease.
  Future<void> disposeIfIdle() async {
    if (_activeUses == 0) {
      await dispose();
    } else {
      _disposeWhenIdleRequested = true;
    }
  }

  Future<HeadlessMessageRuntime> _createRuntime() async {
    StartupDiagnostics.mark(
      'fcm_background_engine:start',
      engineRole: 'background_headless',
    );
    final storage = await _prepareStorage();
    NotificationService.instance.configureStorage(storage);
    NotificationService.instance.setHeadlessMessageDelivery(true);
    return _runtimeFactory(storage);
  }

  Future<void> _disposeRuntime(
    Future<HeadlessMessageRuntime> runtimeFuture,
  ) async {
    final runtime = await runtimeFuture;
    try {
      await runtime.dispose();
    } finally {
      StartupDiagnostics.mark(
        'fcm_background_engine:dispose',
        engineRole: 'background_headless',
      );
    }
  }

  void _scheduleIdleDisposal() {
    _idleDisposal?.cancel();
    _idleDisposal = InboundExecution.withoutScope(
      () => Timer(idleTimeout, () {
        if (_activeUses == 0) {
          unawaited(
            dispose().catchError((Object error) {
              StartupDiagnostics.mark(
                'fcm_background_engine:dispose:failed',
                engineRole: 'background_headless',
              );
            }),
          );
        }
      }),
    );
  }
}
