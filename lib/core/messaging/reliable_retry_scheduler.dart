// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../relay/relay_models.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

import 'reliable_pending_operation_store.dart';
import 'inbound_execution.dart';

typedef ReliableRetryOperation =
    Future<bool> Function(ReliablePendingOperation operation);

class ReliableRetryScheduler {
  static const int defaultMaxOperationsPerTick = 16;
  static const int defaultMaxAttempts = 3;

  final bool Function() _isDisposed;
  final bool Function() _isRelayEnabled;
  final bool Function() _hasPendingOperations;
  final List<ReliablePendingOperation> Function() _pendingOperations;
  final Future<void> Function(String operationId) _removeOperation;
  final Future<void> Function(ReliablePendingOperation)?
  _removeCurrentKeyOperation;
  final Future<void> Function() _persistOperations;
  final ReliableRetryOperation _retryOperation;
  final void Function(ReliablePendingOperation operation, Object error)
  _onError;
  final void Function(ReliablePendingOperation operation) _onGiveUp;
  final void Function(String message) _log;
  final int _maxOperationsPerTick;
  final int _maxAttempts;
  Timer? _timer;
  bool _retryInProgress = false;
  InboundCancellation? _automaticCancellation;
  Completer<void>? _idle;
  bool _automatic = true;
  int _epoch = 0;

  ReliableRetryScheduler({
    required bool Function() isDisposed,
    required bool Function() isRelayEnabled,
    required bool Function() hasPendingOperations,
    required List<ReliablePendingOperation> Function() pendingOperations,
    required Future<void> Function(String operationId) removeOperation,
    Future<void> Function(ReliablePendingOperation)? removeCurrentKeyOperation,
    required Future<void> Function() persistOperations,
    required ReliableRetryOperation retryOperation,
    required void Function(ReliablePendingOperation operation, Object error)
    onError,
    required void Function(ReliablePendingOperation operation) onGiveUp,
    required void Function(String message) log,
    int maxOperationsPerTick = defaultMaxOperationsPerTick,
    int maxAttempts = defaultMaxAttempts,
  }) : _isDisposed = isDisposed,
       _isRelayEnabled = isRelayEnabled,
       _hasPendingOperations = hasPendingOperations,
       _pendingOperations = pendingOperations,
       _removeOperation = removeOperation,
       _removeCurrentKeyOperation = removeCurrentKeyOperation,
       _persistOperations = persistOperations,
       _retryOperation = retryOperation,
       _onError = onError,
       _onGiveUp = onGiveUp,
       _log = log,
       _maxOperationsPerTick = maxOperationsPerTick,
       _maxAttempts = maxAttempts;

  void schedule() {
    if (_isDisposed() || !_automatic) {
      return;
    }
    _timer ??= InboundExecution.withoutScope(
      () => Timer.periodic(const Duration(seconds: 5), (_) {
        if (_retryInProgress) return;
        final epoch = _epoch;
        final execution = InboundExecution(
          deadline: DateTime.now().add(const Duration(minutes: 5)),
          cancellation: _automaticCancellation = InboundCancellation(),
          isNse: false,
          boundedHttp: false,
        );
        unawaited(
          execution.run(() async {
            try {
              await retryDueOperations(
                canContinue: () => epoch == _epoch && execution.canContinue,
              );
            } catch (error) {
              execution.diagnostic.event(
                DiagnosticEventCode.reliableRetry,
                DiagnosticComponent.chat,
                DiagnosticStage.completion,
                DiagnosticResult.deferred,
                reason: classifyDiagnosticError(error),
              );
            } finally {
              _automaticCancellation = null;
            }
          }),
        );
      }),
    );
  }

  void setAutomatic(bool allowed) {
    if (_automatic == allowed) return;
    _automatic = allowed;
    _epoch++;
    if (!allowed) {
      _automaticCancellation?.cancel();
      cancel();
    } else if (_hasPendingOperations()) {
      schedule();
    }
  }

  Future<void> retryDueOperations({
    bool Function()? canContinue,
    bool keyControlsOnly = false,
  }) async {
    final execution = InboundExecution.current;
    while (_retryInProgress) {
      // Timer ticks coalesce; a bounded wake waits for the previous owner.
      if (!keyControlsOnly || execution == null) {
        _log('pending:retry skipped reason=in-progress');
        return;
      }
      if (_isDisposed() || canContinue?.call() == false) return;
      final idle = _idle!.future;
      try {
        await execution.wait(() => idle);
      } on InboundStopped catch (error) {
        execution.diagnostic.event(
          DiagnosticEventCode.reliableRetry,
          DiagnosticComponent.chat,
          DiagnosticStage.admission,
          DiagnosticResult.deferred,
          reason: classifyDiagnosticError(error),
          retryable: true,
        );
        rethrow;
      }
    }
    execution?.check();
    if (_isDisposed() ||
        canContinue?.call() == false ||
        !_isRelayEnabled() ||
        !_hasPendingOperations()) {
      if (!_hasPendingOperations()) {
        cancel();
      }
      return;
    }

    _retryInProgress = true;
    _idle = Completer<void>();
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final operations = _pendingOperations()
        ..sort((a, b) => a.nextAttemptMs.compareTo(b.nextAttemptMs));
      final dueCount = operations
          .where((operation) => operation.nextAttemptMs <= nowMs)
          .length;
      final capped = dueCount > _maxOperationsPerTick;
      _log(
        'pending:retry tick total=${operations.length} due=$dueCount '
        'max=$_maxOperationsPerTick capped=$capped '
        'relayEnabled=${_isRelayEnabled()}',
      );

      var processed = 0;
      for (final operation in operations) {
        if (_isDisposed() || canContinue?.call() == false) break;
        if (keyControlsOnly && !operation.isKeyDelivery) continue;
        if (operation.nextAttemptMs > nowMs) {
          continue;
        }
        if (processed >= _maxOperationsPerTick) {
          break;
        }
        processed += 1;
        _log('pending:retry due ${operation.diagnosticsSummary(nowMs: nowMs)}');
        final deadline = operation.keyDeadlineMs;
        if (deadline != null
            ? deadline <= nowMs
            : operation.attempts >= _maxAttempts) {
          if (deadline != null) {
            AppFileLogger.newContext.event(
              DiagnosticEventCode.reliableRetry,
              DiagnosticComponent.chat,
              DiagnosticStage.validation,
              DiagnosticResult.deferred,
              reason: DiagnosticReason.groupKeyTransportExpired,
              attempt: operation.attempts + 1,
            );
          }
          await _giveUp(
            operation,
            reason: deadline == null ? 'max-attempts-before-send' : 'expired',
          );
          continue;
        }
        try {
          final sent =
              await (InboundExecution.current?.diagnostic ??
                      AppFileLogger.newContext)
                  .trace(
                    DiagnosticEventCode.reliableRetry,
                    DiagnosticComponent.chat,
                    DiagnosticStage.dispatch,
                    () => _retryOperation(operation),
                    attempt: operation.attempts + 1,
                    outcome: (sent) => sent
                        ? DiagnosticResult.success
                        : DiagnosticResult.deferred,
                    reason: (sent) => sent
                        ? DiagnosticReason.none
                        : DiagnosticReason.retryRequired,
                  );
          if (sent) {
            _log(
              'pending:retry sent ${operation.diagnosticsSummary(nowMs: nowMs)}',
            );
            await _remove(operation);
            continue;
          }
          operation.registerFailure();
          if (deadline == null && operation.attempts >= _maxAttempts) {
            await _giveUp(operation, reason: 'max-attempts');
            continue;
          }
          _log('pending:retry deferred ${operation.diagnosticsSummary()}');
          await _persistOperations();
        } on InboundStopped {
          break;
        } on RelayGroupMembershipRejected {
          await _remove(operation);
          continue;
        } catch (error) {
          if (canContinue?.call() == false) break;
          operation.registerFailure();
          if (deadline == null && operation.attempts >= _maxAttempts) {
            await _giveUp(operation, reason: 'max-attempts', error: error);
            continue;
          }
          _log(
            'pending:retry exception ${operation.diagnosticsSummary()} '
            '${operation.isKeyDelivery ? "" : "error=$error"}',
          );
          await _persistOperations();
          _onError(operation, error);
        }
      }

      if (!_hasPendingOperations()) {
        cancel();
      }
    } finally {
      _retryInProgress = false;
      _idle!.complete();
      _idle = null;
    }
  }

  Future<void> stopAndWait() async {
    cancel();
    _automaticCancellation?.cancel();
    await _idle?.future;
  }

  Future<void> _giveUp(
    ReliablePendingOperation operation, {
    required String reason,
    Object? error,
  }) async {
    _log(
      'pending:retry giveup reason=$reason '
      '${operation.diagnosticsSummary()}'
      '${error == null || operation.isKeyDelivery ? "" : " error=$error"}',
    );
    await _remove(operation);
    _onGiveUp(operation);
  }

  Future<void> _remove(ReliablePendingOperation operation) =>
      operation.isKeyDelivery && _removeCurrentKeyOperation != null
      ? _removeCurrentKeyOperation(operation)
      : _removeOperation(operation.operationId);

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}
