// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

import 'package:connectivity_plus/connectivity_plus.dart';

import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';

class ChatControllerLifecycleService {
  ChatControllerLifecycleService({
    required ChatRuntimeApi facade,
    required void Function(String peerId, ChatConnectionStatus status)
    setPeerStatus,
    required void Function() syncBadgeCount,
    Future<void> Function()? reconcileExternalSummaries,
    Future<Duration?> Function()? retryKeyDeliveries,
    required void Function(String message) logQueue,
    required void Function() resumeRecoverableFileQueue,
    required Future<void> Function({required String reason})
    resumePendingOutgoingRelayMedia,
    required Future<void> Function({required String reason})
    resumeInterruptedIncomingMediaQueue,
  }) : _facade = facade,
       _setPeerStatus = setPeerStatus,
       _syncBadgeCount = syncBadgeCount,
       _reconcileExternalSummaries = reconcileExternalSummaries,
       _retryKeyDeliveries = retryKeyDeliveries,
       _logQueue = logQueue,
       _resumeRecoverableFileQueue = resumeRecoverableFileQueue,
       _resumePendingOutgoingRelayMedia = resumePendingOutgoingRelayMedia,
       _resumeInterruptedIncomingMediaQueue =
           resumeInterruptedIncomingMediaQueue;

  final ChatRuntimeApi _facade;

  final void Function(String peerId, ChatConnectionStatus status)
  _setPeerStatus;
  final void Function() _syncBadgeCount;
  final Future<void> Function()? _reconcileExternalSummaries;
  final Future<Duration?> Function()? _retryKeyDeliveries;
  Timer? _keyRetry;
  bool _disposed = false;
  bool _draining = false;
  bool _foreground = true;
  DateTime? _scheduled;

  void keyDeliveryPending() => _scheduleKeys(const Duration(minutes: 1));
  void keyAcknowledgementsPending() => _scheduleKeys(Duration.zero);

  void setForeground(bool foreground) {
    _foreground = foreground;
    if (foreground) return;
    _keyRetry?.cancel();
    _scheduled = null;
  }

  void _scheduleKeys(Duration delay) {
    final at = DateTime.now().add(delay);
    if (!_foreground ||
        _disposed ||
        _scheduled != null && !_scheduled!.isAfter(at)) {
      return;
    }
    _keyRetry?.cancel();
    _scheduled = at;
    _keyRetry = InboundExecution.withoutScope(
      () => Timer(delay, () {
        _scheduled = null;
        unawaited(_drainKeys());
      }),
    );
  }

  Future<void> _drainKeys() async {
    if (!_foreground || _disposed || _draining || _retryKeyDeliveries == null) {
      return;
    }
    _draining = true;
    _scheduled = null;
    _keyRetry?.cancel();
    try {
      final next = await _retryKeyDeliveries();
      if (next != null) _scheduleKeys(next);
    } catch (error) {
      AppFileLogger.context.event(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.recovery,
        DiagnosticResult.deferred,
        checkpoint: DiagnosticCheckpoint.groupKeyDeliveryRetry,
        reason: classifyDiagnosticError(error),
        retryable: true,
      );
      keyDeliveryPending();
    } finally {
      _draining = false;
    }
  }

  final void Function(String message) _logQueue;
  final void Function() _resumeRecoverableFileQueue;
  final Future<void> Function({required String reason})
  _resumePendingOutgoingRelayMedia;
  final Future<void> Function({required String reason})
  _resumeInterruptedIncomingMediaQueue;

  StreamSubscription<String>? _peerConnectedSub;
  StreamSubscription<String>? _peerDisconnectedSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  void start() {
    unawaited(_drainKeys());
    _peerConnectedSub = _facade.peerConnectedStream.listen((peerId) {
      _setPeerStatus(peerId, ChatConnectionStatus.connected);
    });
    _peerDisconnectedSub = _facade.peerDisconnectedStream.listen((peerId) {
      _setPeerStatus(peerId, ChatConnectionStatus.disconnected);
    });
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      results,
    ) {
      if (!_hasNetworkConnectivity(results)) {
        return;
      }
      unawaited(_facade.pollRelay());
      unawaited(_drainKeys());
      _resumeRecoverableFileQueue();
      unawaited(_resumePendingOutgoingRelayMedia(reason: 'connectivity'));
      unawaited(_resumeInterruptedIncomingMediaQueue(reason: 'connectivity'));
    });
  }

  void handleAppResumed() {
    unawaited(_drainKeys());
    final reconcile = _reconcileExternalSummaries;
    if (reconcile != null) {
      unawaited(() async {
        try {
          await reconcile();
          _syncBadgeCount();
          _logQueue('resume summary reconciliation success');
        } catch (_) {
          // Never reset or repair durable storage after a failed read.
          _logQueue('resume summary reconciliation failed');
        }
        await _facade.pollRelay();
      }());
    } else {
      _syncBadgeCount();
      unawaited(_facade.pollRelay());
    }
    _logQueue('resume app lifecycle');
    _resumeRecoverableFileQueue();
    unawaited(_resumePendingOutgoingRelayMedia(reason: 'app-resume'));
    unawaited(_resumeInterruptedIncomingMediaQueue(reason: 'app-resume'));
  }

  Future<void> dispose() async {
    _disposed = true;
    _keyRetry?.cancel();
    await _connectivitySubscription?.cancel();
    await _peerConnectedSub?.cancel();
    await _peerDisconnectedSub?.cancel();
  }

  bool _hasNetworkConnectivity(List<ConnectivityResult> results) {
    return results.any(
      (result) =>
          result == ConnectivityResult.mobile ||
          result == ConnectivityResult.wifi ||
          result == ConnectivityResult.ethernet ||
          result == ConnectivityResult.vpn ||
          result == ConnectivityResult.other,
    );
  }
}
