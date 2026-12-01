// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

enum BackgroundMessageSyncTrigger {
  pushWakeup,
  foregroundPush,
  coldStart,
  appResume,
  manualRetry,
}

typedef RelayCatchUp = Future<int> Function({List<String>? relayServers});
typedef RelayWakeCatchUp =
    Future<int> Function({
      List<String>? relayServers,
      required DateTime deadline,
    });
typedef BackgroundSyncDelay = Future<void> Function(Duration duration);

/// The caller can finish at its OS deadline. Only the drain owns release of
/// the active pass, after any admitted transaction and its cleanup settle.
class BackgroundMessageSyncCoordinator {
  static const _maxPendingRequests = 32;

  BackgroundMessageSyncCoordinator({
    required RelayCatchUp pollRelay,
    RelayWakeCatchUp? pollRelayForWake,
    Duration executionBudget = const Duration(seconds: 20),
    Duration visibilityRetryDelay = const Duration(milliseconds: 300),
    BackgroundSyncDelay delay = _defaultDelay,
  }) : _pollRelay = pollRelay,
       _pollRelayForWake = pollRelayForWake,
       _executionBudget = executionBudget,
       _visibilityRetryDelay = visibilityRetryDelay,
       _delay = delay;

  final RelayCatchUp _pollRelay;
  final RelayWakeCatchUp? _pollRelayForWake;
  final Duration _executionBudget;
  final Duration _visibilityRetryDelay;
  final BackgroundSyncDelay _delay;
  final _pending = <_SyncRequest>{};
  List<_SyncRequest> _active = [];
  InboundCancellation? _activeCancellation;
  Future<void>? _inFlight;
  bool _disposed = false;

  Future<void> requestSync({
    required BackgroundMessageSyncTrigger trigger,
    List<String>? relayServers,
    bool retryForRelayVisibility = false,
    DateTime? deadline,
    InboundCancellation? cancellation,
    Future<void> Function(DateTime deadline)? afterWakePoll,
  }) {
    final now = DateTime.now();
    final cap = now.add(_executionBudget);
    final until = deadline != null && deadline.isBefore(cap) ? deadline : cap;
    void denied(DiagnosticReason reason) {
      AppFileLogger.context.event(
        DiagnosticEventCode.backgroundSync,
        DiagnosticComponent.relay,
        DiagnosticStage.admission,
        DiagnosticResult.deferred,
        reason: reason,
        retryable: true,
      );
    }

    if (_disposed || cancellation?.isCancelled == true) {
      denied(cancellation?.reason ?? DiagnosticReason.cancelled);
      return Future.error(
        InboundStopped(
          InboundRunStatus.cancelled,
          reason: cancellation?.reason,
        ),
      );
    }
    if (!now.isBefore(until)) {
      denied(DiagnosticReason.backgroundExecutionDeadline);
      return Future.error(
        TimeoutException('background relay catch-up deadline'),
      );
    }
    if (_pending.length >= _maxPendingRequests) {
      denied(DiagnosticReason.boundedStateLimitExceeded);
      return Future.error(
        const InboundStopped(
          InboundRunStatus.retryRequired,
          reason: DiagnosticReason.boundedStateLimitExceeded,
        ),
      );
    }
    final request = _SyncRequest(
      deadline: until,
      osWake:
          trigger == BackgroundMessageSyncTrigger.pushWakeup ||
          trigger == BackgroundMessageSyncTrigger.manualRetry,
      relayServers:
          relayServers?.take(_maxPendingRequests).toList() ?? const [],
      retryForVisibility: retryForRelayVisibility,
      afterWakePoll: afterWakePoll,
    );
    void stop(Object error, DiagnosticReason reason) {
      _pending.remove(request);
      request.complete(error);
      if (_active.contains(request) && _active.every((item) => item.isDone)) {
        _activeCancellation?.cancel(reason);
      }
    }

    _pending.add(request);
    request.timer = Timer(
      until.difference(now),
      () => stop(
        TimeoutException('background relay catch-up deadline'),
        DiagnosticReason.backgroundExecutionDeadline,
      ),
    );
    request.detach = cancellation?.listen(
      () => stop(
        InboundStopped(InboundRunStatus.cancelled, reason: cancellation.reason),
        cancellation.reason,
      ),
    );
    _inFlight ??= Future<void>.microtask(_drain);
    return request.completion.future;
  }

  Future<void> _drain() async {
    try {
      while (_pending.isNotEmpty) {
        // A still-live wake can authorize an overlapping pass with a shorter
        // wake. Its deadline cannot extend a pass that already started.
        final osWake = _pending.any((request) => request.osWake);
        final batch = _active = _pending
            .where((request) => request.osWake == osWake)
            .toList();
        _pending.removeAll(batch);
        final deadline = batch
            .map((request) => request.deadline)
            .reduce((first, second) => first.isAfter(second) ? first : second);
        final cancellation = _activeCancellation = InboundCancellation();
        final execution = InboundExecution(
          deadline: deadline,
          cancellation: cancellation,
          limits: InboundLimits(
            maxBytes: 64 * 1024 * 1024,
            finishReserve:
                osWake && _executionBudget > const Duration(seconds: 1)
                ? const Duration(milliseconds: 250)
                : Duration.zero,
            minimumOperationTime: const Duration(milliseconds: 1),
          ),
          diagnostic: AppFileLogger.newContext,
          isNse: false,
        );
        final diagnostic = execution.diagnostic;
        diagnostic.event(
          DiagnosticEventCode.backgroundSync,
          DiagnosticComponent.relay,
          DiagnosticStage.admission,
          DiagnosticResult.start,
        );
        Object? failure;
        try {
          Future<int> run() => _runPass(batch, execution, osWake: osWake);
          final fetched = await (osWake
              ? execution.run(run)
              : InboundExecution.withoutScope(() => diagnostic.run(run)));
          execution.check();
          diagnostic.event(
            DiagnosticEventCode.backgroundSync,
            DiagnosticComponent.relay,
            DiagnosticStage.completion,
            DiagnosticResult.success,
            count: fetched,
          );
        } catch (error) {
          failure = error;
          diagnostic.event(
            DiagnosticEventCode.backgroundSync,
            DiagnosticComponent.relay,
            DiagnosticStage.completion,
            error is InboundStopped
                ? inboundStatusResult(error.status)
                : DiagnosticResult.failed,
            reason: classifyDiagnosticError(error),
            retryable: true,
          );
        } finally {
          diagnostic.event(
            DiagnosticEventCode.backgroundSync,
            DiagnosticComponent.relay,
            DiagnosticStage.cleanup,
            DiagnosticResult.success,
          );
          for (final request in batch) {
            request.complete(failure);
          }
          _active = [];
          _activeCancellation = null;
        }
      }
    } finally {
      _inFlight = null;
    }
  }

  Future<int> _runPass(
    List<_SyncRequest> batch,
    InboundExecution execution, {
    required bool osWake,
  }) async {
    final servers =
        batch
            .expand((request) => request.relayServers)
            .map((server) => server.trim())
            .where((server) => server.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    Future<int> poll([List<String>? relayServers]) async {
      execution.check(network: true);
      try {
        final wakePoll = _pollRelayForWake;
        final result = await (osWake && wakePoll != null
            ? wakePoll(relayServers: relayServers, deadline: execution.deadline)
            : _pollRelay(relayServers: relayServers));
        execution.check();
        return result;
      } on InboundStopped {
        rethrow;
      } on TimeoutException {
        rethrow;
      } catch (error) {
        execution.check();
        execution.diagnostic.event(
          DiagnosticEventCode.backgroundSync,
          DiagnosticComponent.relay,
          DiagnosticStage.download,
          DiagnosticResult.deferred,
          reason: classifyDiagnosticError(error),
          retryable: true,
        );
        return 0;
      }
    }

    var fetched = servers.isEmpty ? 0 : await poll(servers);
    if (fetched == 0) fetched = await poll();
    if (fetched == 0 &&
        _pending.isEmpty &&
        batch.any((request) => !request.isDone && request.retryForVisibility) &&
        _visibilityRetryDelay > Duration.zero &&
        execution.remaining > _visibilityRetryDelay) {
      await _delay(_visibilityRetryDelay);
      fetched += await poll();
    }
    final followUp = batch
        .where((request) => !request.isDone)
        .map((request) => request.afterWakePoll)
        .nonNulls
        .firstOrNull;
    if (followUp != null) {
      execution.check();
      await followUp(execution.deadline);
    }
    return fetched;
  }

  Future<void> dispose() async {
    _disposed = true;
    _activeCancellation?.cancel();
    for (final request in [..._active, ..._pending]) {
      request.complete(const InboundStopped(InboundRunStatus.cancelled));
    }
    _pending.clear();
    await _inFlight;
  }

  static Future<void> _defaultDelay(Duration duration) =>
      Future<void>.delayed(duration);
}

class _SyncRequest {
  _SyncRequest({
    required this.deadline,
    required this.osWake,
    required this.relayServers,
    required this.retryForVisibility,
    required this.afterWakePoll,
  });

  final DateTime deadline;
  final bool osWake;
  final List<String> relayServers;
  final bool retryForVisibility;
  final Future<void> Function(DateTime)? afterWakePoll;
  final completion = Completer<void>();
  Timer? timer;
  void Function()? detach;
  bool get isDone => completion.isCompleted;

  void complete(Object? error) {
    if (isDone) return;
    timer?.cancel();
    detach?.call();
    if (error == null) {
      completion.complete();
    } else {
      completion.completeError(error);
    }
  }
}
