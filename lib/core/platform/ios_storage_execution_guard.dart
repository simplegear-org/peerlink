// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import '../messaging/inbound_execution.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

/// Finite UIKit assertion shared by storage scopes in the Runner isolate.
/// NSE uses its own OS deadline and does not expose the UIApplication bridge.
final class IosStorageExecutionGuard {
  IosStorageExecutionGuard._(this._lease, this._execution);

  static const _channel = MethodChannel('peerlink/mutation_background_task');
  static _StorageExecutionLease? _active;
  static bool _runnerBridgeEnabled = false;

  /// Only the Runner entrypoint has a UIKit task channel. NSE never calls it.
  static void enableRunnerBridge() {
    _runnerBridgeEnabled = true;
    _channel.setMethodCallHandler((call) async {
      final lease = _active;
      if (call.method == 'expired' &&
          lease != null &&
          call.arguments == lease.token) {
        lease.expire();
        lease.report(
          DiagnosticStage.cleanup,
          DiagnosticResult.deferred,
          reason: DiagnosticReason.storageExecutionExpired,
        );
      }
    });
  }

  @visibleForTesting
  static void disableRunnerBridgeForTesting() {
    assert(_active == null);
    _runnerBridgeEnabled = false;
    _channel.setMethodCallHandler(null);
  }

  final _StorageExecutionLease? _lease;
  final InboundExecution? _execution;
  bool _released = false;

  static Future<IosStorageExecutionGuard> acquire({
    bool cleanup = false,
  }) async {
    final execution = cleanup ? null : InboundExecution.current;
    execution?.check();
    if (!_runnerBridgeEnabled) {
      return IosStorageExecutionGuard._(null, execution);
    }
    final existing = _active;
    final lease = existing ?? (_active = _StorageExecutionLease());
    final guard = IosStorageExecutionGuard._(lease, execution);
    lease.users++;
    if (execution != null) {
      lease.executions.update(
        execution,
        (users) => users + 1,
        ifAbsent: () => 1,
      );
    }
    try {
      await lease.started;
      guard.check();
      if (existing != null && !await _invoke<bool>('validate', lease.token)) {
        lease.expire();
      }
      guard.check();
      return guard;
    } catch (error) {
      lease.report(
        DiagnosticStage.admission,
        DiagnosticResult.deferred,
        reason: lease.expired
            ? DiagnosticReason.storageExecutionExpired
            : DiagnosticReason.leaseUnavailable,
      );
      await guard.release();
      if (error is InboundStopped) rethrow;
      throw StorageExecutionDenied(
        lease.expired
            ? DiagnosticReason.storageExecutionExpired
            : DiagnosticReason.leaseUnavailable,
      );
    }
  }

  void check() {
    _execution?.check();
    if (_lease?.expired == true) {
      throw const StorageExecutionDenied(
        DiagnosticReason.storageExecutionExpired,
      );
    }
  }

  static Future<T> _invoke<T>(String method, String token) async =>
      await _channel
              .invokeMethod<T>(method, {'token': token})
              .timeout(const Duration(seconds: 2))
          as T;

  Future<void> release() async {
    final lease = _lease;
    if (_released || lease == null) return;
    _released = true;
    if (_execution case final execution?) {
      final users = lease.executions[execution]!;
      if (users == 1) {
        lease.executions.remove(execution);
      } else {
        lease.executions[execution] = users - 1;
      }
    }
    if (--lease.users != 0) return;
    _active = null;
    try {
      await _channel
          .invokeMethod<void>('end', {'token': lease.token})
          .timeout(const Duration(seconds: 2));
      lease.report(DiagnosticStage.cleanup, DiagnosticResult.success);
    } catch (_) {
      // Native expiration owns an outstanding assertion. Never retry a
      // durable storage operation because the assertion release was unconfirmed.
      lease.report(
        DiagnosticStage.cleanup,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.leaseUnavailable,
      );
    }
  }
}

class _StorageExecutionLease {
  final DiagnosticContext diagnostic = AppFileLogger.newContext;
  String get token => diagnostic.operationId;
  late final Future<bool> started = _begin();
  int users = 0;
  bool expired = false;
  final executions = <InboundExecution, int>{};

  void expire() {
    expired = true;
    for (final execution in executions.keys.toList()) {
      execution.cancellation.cancel(DiagnosticReason.storageExecutionExpired);
    }
  }

  Future<bool> _begin() async {
    report(DiagnosticStage.admission, DiagnosticResult.start);
    final active = await IosStorageExecutionGuard._invoke<bool>('begin', token);
    if (!active) {
      throw const StorageExecutionDenied(DiagnosticReason.leaseUnavailable);
    }
    report(DiagnosticStage.admission, DiagnosticResult.success);
    return active;
  }

  void report(
    DiagnosticStage stage,
    DiagnosticResult result, {
    DiagnosticReason reason = DiagnosticReason.none,
  }) => diagnostic.event(
    DiagnosticEventCode.storageExecutionLease,
    DiagnosticComponent.storage,
    stage,
    result,
    reason: reason,
    count: users,
  );
}

class StorageExecutionDenied implements Exception, DiagnosticFailure {
  const StorageExecutionDenied(this.diagnosticReason);
  @override
  final DiagnosticReason diagnosticReason;
}
