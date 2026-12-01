// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import '../../features/notifications/domain/verified_notification_presentation.dart';

enum InboundRunStatus {
  completed,
  partial,
  deadlineReached,
  cancelled,
  storageUnavailable,
  networkUnavailable,
  retryRequired,
  fatalConfigurationError,
}

/// Request-local diagnostic codes only: no IDs, exception text or content.
enum InboundDiagnostic {
  storageUnavailable,
  keychainUnavailable,
  relayTimeout,
  envelopeAuthenticationFailure,
  decryptDeferred,
  mediaDeferred,
  nseExpiration,
}

/// Fixed diagnostics only; never include envelope IDs, errors or user content.
class InboundRunResult {
  const InboundRunResult(this.status, {this.handled = 0, this.bytes = 0});
  final InboundRunStatus status;
  final int handled;
  final int bytes;
}

class InboundStopped implements Exception, DiagnosticFailure {
  const InboundStopped(this.status, {DiagnosticReason? reason})
    : _reason = reason;
  final InboundRunStatus status;
  final DiagnosticReason? _reason;
  @override
  DiagnosticReason get diagnosticReason =>
      _reason ?? inboundStatusReason(status);
}

class InboundCancellation {
  final _cancelled = Completer<void>();
  final _listeners = <void Function()>{};
  bool get isCancelled => _cancelled.isCompleted;
  DiagnosticReason _reason = DiagnosticReason.cancelled;
  DiagnosticReason get reason => _reason;
  Future<void> get whenCancelled => _cancelled.future;
  void cancel([DiagnosticReason reason = DiagnosticReason.cancelled]) {
    if (isCancelled) return;
    _reason = reason;
    _cancelled.complete();
    final listeners = List.of(_listeners);
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  void Function() listen(void Function() listener) {
    if (isCancelled) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }
}

class InboundLimits {
  const InboundLimits({
    this.maxMessages = 10,
    this.maxBytes = 512 * 1024,
    this.maxBlobBytes = 0,
    this.finishReserve = const Duration(milliseconds: 500),
    this.minimumOperationTime = const Duration(milliseconds: 100),
  });
  final int maxMessages;

  /// Total HTTP response body bytes across replicas, including JSON/base64.
  final int maxBytes;

  /// Zero defers attachments; nonzero requires a bounded blob port.
  final int maxBlobBytes;
  final Duration finishReserve;
  final Duration minimumOperationTime;
  bool get isValid =>
      maxMessages > 0 &&
      maxBytes > 0 &&
      maxBlobBytes >= 0 &&
      finishReserve >= Duration.zero &&
      minimumOperationTime > Duration.zero;
}

/// A request-local reservation. Failure retains the full cap; only a completed
/// bounded download may return unused capacity. Concurrent work stays reserved.
class InboundBlobReservation {
  InboundBlobReservation._(this._execution, this._reserved);
  final InboundExecution _execution;
  final int _reserved;
  bool _completed = false;

  void complete(int actualBytes) {
    if (_completed || actualBytes <= 0 || actualBytes > _reserved) {
      throw StateError('Invalid blob reservation completion');
    }
    _completed = true;
    _execution.blobBytes -= _reserved - actualBytes;
  }
}

/// Request-owned admission and waiting. No ambient/global execution state.
/// A stopped await cannot cancel native SQL/crypto already running. Owners must
/// retain those resources until idle and check again before subsequent effects.
class InboundExecution {
  InboundExecution({
    required this.deadline,
    required this.cancellation,
    this.limits = const InboundLimits(),
    DateTime Function()? now,
    DiagnosticContext? diagnostic,
    this.isNse = true,
    this.boundedHttp = true,
  }) : diagnostic = isNse
           ? (diagnostic ?? AppFileLogger.context).forProcess(
               DiagnosticProcessRole.nse,
             )
           : (diagnostic ?? AppFileLogger.context),
       _now = now ?? _elapsedClock();
  final DiagnosticContext diagnostic;
  final bool isNse;
  final bool boundedHttp;

  /// The request scope propagates through existing callbacks and adapters.
  /// Admission is local to this async graph, including detached continuations.
  static InboundExecution? get current =>
      Zone.current[#peerlinkInboundExecution] as InboundExecution?;

  T run<T>(T Function() operation) => diagnostic.run(
    () => runZoned(operation, zoneValues: {#peerlinkInboundExecution: this}),
  );

  /// A lifetime-owned timer is admitted by its own lifecycle at each tick.
  static T withoutScope<T>(T Function() operation) => current == null
      ? operation()
      : runZoned(operation, zoneValues: {#peerlinkInboundExecution: null});
  static DateTime Function() _elapsedClock() {
    final started = DateTime.now();
    final elapsed = Stopwatch()..start();
    return () => started.add(elapsed.elapsed);
  }

  final DateTime deadline;
  final InboundCancellation cancellation;
  final InboundLimits limits;
  final DateTime Function() _now;
  InboundRunStatus? _stopped;
  final Set<InboundDiagnostic> _diagnostics = {};
  Set<InboundDiagnostic> get diagnostics => Set.unmodifiable(_diagnostics);
  void diagnose(InboundDiagnostic reason) {
    if (!_diagnostics.add(reason)) return;
    diagnostic.event(
      DiagnosticEventCode.inboundDiagnostic,
      DiagnosticComponent.nse,
      switch (reason) {
        InboundDiagnostic.storageUnavailable ||
        InboundDiagnostic.keychainUnavailable => DiagnosticStage.admission,
        InboundDiagnostic.relayTimeout => DiagnosticStage.download,
        InboundDiagnostic.envelopeAuthenticationFailure =>
          DiagnosticStage.validation,
        InboundDiagnostic.decryptDeferred => DiagnosticStage.decrypt,
        _ => DiagnosticStage.completion,
      },
      DiagnosticResult.deferred,
      reason: switch (reason) {
        InboundDiagnostic.storageUnavailable =>
          DiagnosticReason.storageUnavailable,
        InboundDiagnostic.keychainUnavailable =>
          DiagnosticReason.keychainUnavailable,
        InboundDiagnostic.relayTimeout => DiagnosticReason.networkTimeout,
        InboundDiagnostic.envelopeAuthenticationFailure =>
          DiagnosticReason.authenticationFailure,
        InboundDiagnostic.decryptDeferred => DiagnosticReason.decryptDeferred,
        InboundDiagnostic.mediaDeferred => DiagnosticReason.mediaDeferred,
        InboundDiagnostic.nseExpiration => DiagnosticReason.nseExpiration,
      },
      retryable: true,
    );
  }

  int receivedBytes = 0;
  int blobBytes = 0;

  Duration get remaining => deadline.difference(_now()) - limits.finishReserve;

  void stop(InboundRunStatus status) => _stopped ??= status;

  bool get canContinue {
    try {
      check();
      return true;
    } on InboundStopped {
      return false;
    }
  }

  Duration networkTimeout(Duration maximum) {
    check(network: true);
    return remaining < maximum ? remaining : maximum;
  }

  InboundStopped _failure(InboundRunStatus status) => InboundStopped(
    status,
    reason: switch (status) {
      InboundRunStatus.cancelled => cancellation.reason,
      InboundRunStatus.deadlineReached when !isNse =>
        DiagnosticReason.backgroundExecutionDeadline,
      _ => null,
    },
  );

  void check({bool network = false}) {
    if (cancellation.isCancelled) stop(InboundRunStatus.cancelled);
    if (remaining <= Duration.zero ||
        (network && remaining < limits.minimumOperationTime)) {
      stop(InboundRunStatus.deadlineReached);
      if (isNse) diagnose(InboundDiagnostic.nseExpiration);
    }
    if (_stopped case final status?) throw _failure(status);
  }

  void receiveBytes(int count) {
    check();
    if (count < 0 || count > limits.maxBytes - receivedBytes) {
      throw const InboundStopped(InboundRunStatus.partial);
    }
    receivedBytes += count;
  }

  void admitBlob(int bytes) {
    check(network: true);
    if (bytes <= 0 || bytes > limits.maxBlobBytes - blobBytes) {
      throw const InboundStopped(InboundRunStatus.retryRequired);
    }
    blobBytes += bytes;
  }

  InboundBlobReservation reserveBlob(int maxBytes) {
    admitBlob(maxBytes);
    return InboundBlobReservation._(this, maxBytes);
  }

  Future<T> wait<T>(
    Future<T> Function() operation, {
    bool network = false,
  }) async {
    check(network: network);
    final terminal = Completer<T>();
    final timer = Timer(remaining, () {
      if (isNse) diagnose(InboundDiagnostic.nseExpiration);
      stop(InboundRunStatus.deadlineReached);
      if (!terminal.isCompleted) {
        terminal.completeError(_failure(InboundRunStatus.deadlineReached));
      }
    });
    // A cancellable listener rather than Future.any: completed executions must
    // not accumulate listeners on a long-lived caller cancellation future.
    final removeListener = cancellation.listen(() {
      stop(InboundRunStatus.cancelled);
      if (!terminal.isCompleted) {
        terminal.completeError(_failure(InboundRunStatus.cancelled));
      }
    });
    Future<T>.sync(operation).then(
      (value) {
        if (!terminal.isCompleted) terminal.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!terminal.isCompleted) terminal.completeError(error, stack);
      },
    );
    try {
      final value = await terminal.future;
      check();
      return value;
    } finally {
      timer.cancel();
      removeListener();
    }
  }
}

DiagnosticReason inboundStatusReason(InboundRunStatus status) =>
    switch (status) {
      InboundRunStatus.completed => DiagnosticReason.none,
      InboundRunStatus.deadlineReached => DiagnosticReason.nseExpiration,
      InboundRunStatus.cancelled => DiagnosticReason.cancelled,
      InboundRunStatus.storageUnavailable =>
        DiagnosticReason.storageUnavailable,
      InboundRunStatus.networkUnavailable => DiagnosticReason.relayUnavailable,
      InboundRunStatus.fatalConfigurationError =>
        DiagnosticReason.invalidConfiguration,
      _ => DiagnosticReason.retryRequired,
    };

DiagnosticResult inboundStatusResult(InboundRunStatus status) =>
    switch (status) {
      InboundRunStatus.completed => DiagnosticResult.success,
      InboundRunStatus.cancelled => DiagnosticResult.cancelled,
      InboundRunStatus.fatalConfigurationError => DiagnosticResult.failed,
      _ => DiagnosticResult.deferred,
    };

enum InboundMessageType { text, media, other }

/// Local verified projection, never an APNs payload or a diagnostic result.
class InboundNotification {
  const InboundNotification({
    this.verifiedLabel,
    this.type = InboundMessageType.other,
    this.presentation,
  });
  final String? verifiedLabel;
  final InboundMessageType type;
  final VerifiedNotificationPresentation? presentation;
  String get displayLabel =>
      verifiedLabel?.trim().isNotEmpty == true ? verifiedLabel! : 'PeerLink';
}

typedef InboundNotificationSink =
    Future<void> Function(InboundNotification value);
