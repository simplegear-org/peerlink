// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../relay/relay_client.dart';
import '../relay/relay_models.dart';
import '../security/session_manager.dart';
import 'reliable_codec.dart' show buildReliableGroupSignaturePayload;
import 'inbound_execution.dart';
import 'bounded_inbound_pipeline.dart';
import '../relay/bounded_relay_port.dart';

typedef ReliableRelaySignaturePayloadBuilder =
    Uint8List Function({
      required String envelopeId,
      required String from,
      required String to,
      required int timestampMs,
      required int ttlSeconds,
      required Uint8List payload,
    });

typedef ReliableRelayAckPayloadBuilder =
    Uint8List Function({
      required String id,
      required String from,
      required String to,
      required int timestampMs,
    });

typedef ReliableRelayEnvelopeHandler =
    Future<bool> Function({
      required String envelopeId,
      required String fromPeerId,
      String? groupId,
      required int timestampMs,
      required Uint8List bytes,
    });
typedef ReliableRelayCursorLoader = Future<String?> Function();
typedef ReliableRelayCursorCommitter = Future<void> Function(String? cursor);

/// Headless-safe relay catch-up operation.
///
/// Owns fetch, validation, durable-delivery acknowledgement and cursor
/// progression. It deliberately has no UI, bootstrap, TURN, DHT or presence
/// dependency; [RelayClient] retains shared availability-aware routing.
class ReliableRelayCatchUp {
  final RelayClient _relay;
  final SessionManager _sessions;
  final String _selfId;
  final Duration _activePollInterval;
  final Duration _idlePollInterval;
  final Duration? _deferredPollInterval;
  final bool _allowPeriodicPoll;
  final bool Function() _isDisposed;
  final bool Function() _isRelayEnabled;
  final bool Function() _isInboundReady;
  final ReliableRelaySignaturePayloadBuilder _buildSignaturePayload;
  final ReliableRelayAckPayloadBuilder _buildAckSignaturePayload;
  final ReliableRelayEnvelopeHandler _handleReliableEnvelope;
  final void Function(String message) _log;
  final ReliableRelayCursorLoader? _loadCommittedCursor;
  final ReliableRelayCursorCommitter? _commitCursor;

  Timer? _pollTimer;
  Duration? _timerInterval;
  bool _periodicEnabled = true;
  bool _foregroundAllowed = true;
  int _foregroundEpoch = 0;
  bool _lastBatchDeferred = false;
  String? _committedFetchCursor;
  int _emptyPollStreak = 0;
  Future<int>? _pollInFlight;
  bool Function()? _activePollAdmission;
  bool _activePollIsWake = false;
  InboundCancellation? _foregroundCancellation;
  bool _hasDeferredReplayPending = false;
  bool _cursorRestored = false;
  BoundedInboundPipeline? _boundedPipeline;
  final Map<String, _PendingRelayAck> _pendingAcks =
      <String, _PendingRelayAck>{};

  ReliableRelayCatchUp({
    required RelayClient relay,
    required SessionManager sessions,
    required String selfId,
    required Duration activePollInterval,
    required Duration idlePollInterval,
    Duration? deferredPollInterval,
    bool allowPeriodicPoll = true,
    required bool Function() isDisposed,
    required bool Function() isRelayEnabled,
    required bool Function() isInboundReady,
    required ReliableRelaySignaturePayloadBuilder buildSignaturePayload,
    required ReliableRelayAckPayloadBuilder buildAckSignaturePayload,
    required ReliableRelayEnvelopeHandler handleReliableEnvelope,
    required void Function(String message) log,
    ReliableRelayCursorLoader? loadCommittedCursor,
    ReliableRelayCursorCommitter? commitCursor,
  }) : _relay = relay,
       _sessions = sessions,
       _selfId = selfId,
       _activePollInterval = activePollInterval,
       _idlePollInterval = idlePollInterval,
       _deferredPollInterval = deferredPollInterval,
       _allowPeriodicPoll = allowPeriodicPoll,
       _isDisposed = isDisposed,
       _isRelayEnabled = isRelayEnabled,
       _isInboundReady = isInboundReady,
       _buildSignaturePayload = buildSignaturePayload,
       _buildAckSignaturePayload = buildAckSignaturePayload,
       _handleReliableEnvelope = handleReliableEnvelope,
       _log = log,
       _loadCommittedCursor = loadCommittedCursor,
       _commitCursor = commitCursor;

  void setForegroundAllowed(bool allowed) {
    if (_foregroundAllowed == allowed) return;
    _foregroundAllowed = allowed;
    _foregroundEpoch++;
    if (allowed) {
      _retunePollTimer();
    } else {
      _foregroundCancellation?.cancel();
      _pollTimer?.cancel();
      _pollTimer = null;
      _timerInterval = null;
    }
    AppFileLogger.newContext.event(
      DiagnosticEventCode.relayPollLifecycle,
      DiagnosticComponent.relay,
      DiagnosticStage.admission,
      allowed ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: allowed ? DiagnosticReason.none : DiagnosticReason.retryRequired,
    );
  }

  Future<int> poll({List<String>? relayServers}) {
    if (!_foregroundAllowed) return Future<int>.value(0);
    final epoch = _foregroundEpoch;
    return _startPoll(
      relayServers: relayServers,
      canContinue: () => _foregroundAllowed && _foregroundEpoch == epoch,
    );
  }

  Future<int> pollForWake({
    List<String>? relayServers,
    required DateTime deadline,
  }) async {
    final execution = InboundExecution.current;
    bool canContinue() =>
        !_isDisposed() &&
        (execution?.canContinue ?? DateTime.now().isBefore(deadline));
    if (!canContinue()) return 0;
    final result = await _startPoll(
      relayServers: relayServers,
      canContinue: canContinue,
      wake: true,
    );
    if (!canContinue()) {
      execution?.check();
      throw TimeoutException('Relay wake deadline exhausted');
    }
    return result;
  }

  Future<int> _startPoll({
    List<String>? relayServers,
    required bool Function() canContinue,
    bool wake = false,
  }) {
    if (!canContinue() || _isDisposed()) return Future<int>.value(0);
    final active = _pollInFlight;
    if (active != null) {
      final admission = _activePollAdmission;
      final requiresHandoff =
          admission?.call() == false || (wake && !_activePollIsWake);
      if (!requiresHandoff) return active;
      // Wait for the old owner to settle, not merely its caller's timeout.
      // A cancelled foreground pass cannot satisfy a new OS wake.
      return active.then((count) {
        if (!canContinue() || _isDisposed()) return 0;
        if (count > 0 && admission?.call() == true) return count;
        AppFileLogger.context.event(
          DiagnosticEventCode.relayPollLifecycle,
          DiagnosticComponent.relay,
          DiagnosticStage.recovery,
          DiagnosticResult.start,
          reason: DiagnosticReason.retryRequired,
        );
        return _startPoll(
          relayServers: relayServers,
          canContinue: canContinue,
          wake: wake,
        );
      });
    }
    final foreground = !wake && InboundExecution.current == null;
    final execution = foreground
        ? InboundExecution(
            deadline: DateTime.now().add(const Duration(minutes: 5)),
            cancellation: _foregroundCancellation = InboundCancellation(),
            isNse: false,
            boundedHttp: false,
            limits: const InboundLimits(finishReserve: Duration.zero),
          )
        : InboundExecution.current;
    bool admitted() => canContinue() && (execution?.canContinue ?? true);
    _activePollAdmission = admitted;
    _activePollIsWake = wake;
    Future<int> poll() =>
        _poll(relayServers: relayServers, canContinue: admitted);
    final Future<int> running = execution == null
        ? AppFileLogger.context.run(poll)
        : execution.run(poll);
    return _pollInFlight = running.whenComplete(() {
      _pollInFlight = null;
      _activePollAdmission = null;
      _activePollIsWake = false;
      _foregroundCancellation = null;
    });
  }

  Future<int> _poll({
    List<String>? relayServers,
    required bool Function() canContinue,
  }) async {
    await _boundedPipeline?.waitForIdle();
    if (_isDisposed() || !canContinue()) {
      return 0;
    }
    if (!_isRelayEnabled()) {
      _log('messageRelay:poll skip reason=not enabled');
      return 0;
    }
    if (!_isInboundReady()) {
      _log('messageRelay:poll skip reason=inbound-not-ready');
      return 0;
    }

    final normalizedRelayServers =
        (relayServers ?? const <String>[])
            .map((item) => item.trim())
            .where((item) => item.isNotEmpty)
            .toSet()
            .toList(growable: false)
          ..sort();

    final shouldLogEmptyPoll =
        _emptyPollStreak == 0 || _emptyPollStreak % 10 == 0;
    try {
      await _restoreCursorIfNeeded();
      if (!canContinue()) return 0;
      await _retryPendingAcks(canContinue);
      if (!canContinue()) return 0;
      if (shouldLogEmptyPoll) {
        _log(
          'messageRelay:poll start selfId=$_selfId '
          'committedCursor=$_committedFetchCursor '
          'emptyStreak=$_emptyPollStreak relayHint=${normalizedRelayServers.length}',
        );
      }
      final result = normalizedRelayServers.isEmpty
          ? await _relay.fetch(
              _selfId,
              cursor: _committedFetchCursor,
              limit: 50,
            )
          : await _relay.fetchFromServers(
              _selfId,
              servers: normalizedRelayServers,
              cursor: _committedFetchCursor,
              limit: 50,
            );

      final hasMessages = result.messages.isNotEmpty;
      if (!canContinue() || _isDisposed()) {
        if (hasMessages) _hasDeferredReplayPending = true;
        return 0;
      }
      if (result.allServersUnavailable) {
        _log('messageRelay:poll unavailable selfId=$_selfId');
      }
      if (hasMessages || shouldLogEmptyPoll) {
        _log(
          'messageRelay:poll received messages=${result.messages.length} cursor=${result.cursor}',
        );
      }

      int processedCount = 0;
      var acknowledgedCount = 0;
      var allMessagesAcked = true;
      for (final fetchedEnvelope in result.fetchedMessages) {
        if (!canContinue() || _isDisposed()) {
          allMessagesAcked = false;
          break;
        }
        final envelope = fetchedEnvelope.envelope;
        _log(
          'messageRelay:poll processing envelope id=${envelope.id} '
          'from=${envelope.from} to=${envelope.to} '
          'group=${envelope.groupId ?? ""} recipients=${envelope.recipients?.length ?? 0}',
        );
        final acked = await _handleRelayEnvelope(
          fetchedEnvelope,
          canContinue: canContinue,
        );
        if (!acked) {
          allMessagesAcked = false;
        } else {
          acknowledgedCount++;
        }
        processedCount++;
      }

      if (!canContinue() || _isDisposed()) {
        if (hasMessages) _hasDeferredReplayPending = true;
        AppFileLogger.context.event(
          DiagnosticEventCode.relayPollLifecycle,
          DiagnosticComponent.relay,
          DiagnosticStage.completion,
          DiagnosticResult.deferred,
          reason: DiagnosticReason.retryRequired,
          count: acknowledgedCount,
        );
        return 0;
      }
      final candidateCursor = result.cursor;
      if (allMessagesAcked) {
        if (_hasDeferredReplayPending && !hasMessages) {
          _log(
            'messageRelay:poll cursor retained '
            'committed=$_committedFetchCursor '
            'candidate=$candidateCursor reason=deferred-replay-pending',
          );
        } else {
          await _commitCursorAndAdvance(candidateCursor);
          _hasDeferredReplayPending = false;
        }
      } else {
        _hasDeferredReplayPending = true;
        _log(
          'messageRelay:poll cursor retained '
          'committed=$_committedFetchCursor candidate=$candidateCursor',
        );
      }

      if (hasMessages || result.allServersUnavailable) {
        AppFileLogger.context.event(
          DiagnosticEventCode.relayPollLifecycle,
          DiagnosticComponent.relay,
          DiagnosticStage.completion,
          allMessagesAcked && !result.allServersUnavailable
              ? DiagnosticResult.success
              : DiagnosticResult.deferred,
          reason: result.allServersUnavailable
              ? DiagnosticReason.relayUnavailable
              : allMessagesAcked
              ? DiagnosticReason.none
              : DiagnosticReason.retryRequired,
          count: acknowledgedCount,
        );
      }
      if (result.allServersUnavailable) {
        _retunePollTimer();
        return 0;
      }
      // Repeated undecryptable batches are not progress. Periodic retries use
      // the existing idle cadence; push/resume/key-recovery polls still run now.
      _lastBatchDeferred = hasMessages && acknowledgedCount == 0;
      if (acknowledgedCount > 0) {
        _emptyPollStreak = 0;
      } else {
        _emptyPollStreak += 1;
      }
      if (hasMessages && acknowledgedCount == 0 && _emptyPollStreak == 5) {
        AppFileLogger.context.event(
          DiagnosticEventCode.reliableRetry,
          DiagnosticComponent.relay,
          DiagnosticStage.recovery,
          DiagnosticResult.deferred,
          reason: DiagnosticReason.retryRequired,
          checkpoint: DiagnosticCheckpoint.relayPollBackoff,
          count: _emptyPollStreak,
          retryable: true,
        );
      }
      if (hasMessages || shouldLogEmptyPoll) {
        _log(
          'messageRelay:poll complete processed=$processedCount emptyStreak=$_emptyPollStreak',
        );
      }
      _retunePollTimer();
      // A positive catch-up result must certify durable handling and ACK for
      // the complete batch; callers use it to suppress redundant hinted polls.
      return allMessagesAcked ? processedCount : 0;
    } catch (error, stack) {
      _log('messageRelay:poll error=$error stack=$stack');
      return 0;
    }
  }

  Future<void> _restoreCursorIfNeeded() async {
    if (_cursorRestored) {
      return;
    }
    final restored = await _loadCommittedCursor?.call();
    _committedFetchCursor = restored?.trim().isEmpty ?? true
        ? null
        : restored!.trim();
    _cursorRestored = true;
  }

  Future<void> _commitCursorAndAdvance(String? candidateCursor) async {
    await _commitCursor?.call(candidateCursor);
    _committedFetchCursor = candidateCursor;
  }

  /// Retain resources until an already-started durable receive has settled.
  Future<void> waitForIdle() async {
    await _pollInFlight;
    await _boundedPipeline?.waitForIdle();
  }

  /// One adapter per reliable owner, sharing signature/ACK/cursor ownership.
  /// Bounded batches intentionally retain the foreground committed cursor;
  /// ACKed items disappear and unfinished items remain eligible for replay.
  BoundedInboundPipeline createBoundedPipeline({
    Future<void> Function(InboundExecution)? drainMedia,
    String? priorityEnvelopeId,
    bool Function()? isConfigurationValid,
    required Future<InboundDeliveryOutcome> Function({
      required String envelopeId,
      required String fromPeerId,
      String? groupId,
      required int timestampMs,
      required Uint8List bytes,
      required InboundExecution execution,
    })
    handle,
    required InboundNotificationSink notify,
  }) {
    if (_boundedPipeline != null) {
      throw StateError('Bounded adapter already bound');
    }
    final relay = _relay;
    return _boundedPipeline = BoundedInboundPipeline(
      drainMedia: drainMedia,
      fetch: (execution) async {
        execution.check(network: true);
        if (_pollInFlight != null) {
          throw const InboundStopped(InboundRunStatus.retryRequired);
        }
        if (_isDisposed() ||
            relay is! BoundedRelayPort ||
            !(isConfigurationValid?.call() ?? true)) {
          throw const InboundStopped(InboundRunStatus.fatalConfigurationError);
        }
        if (!_isInboundReady()) {
          throw const InboundStopped(InboundRunStatus.storageUnavailable);
        }
        if (!_isRelayEnabled()) {
          throw const InboundStopped(InboundRunStatus.networkUnavailable);
        }
        await _restoreCursorIfNeeded();
        execution.check(network: true);
        return (relay as BoundedRelayPort).fetchBounded(
          _selfId,
          execution,
          cursor: _committedFetchCursor,
          priorityEnvelopeId: priorityEnvelopeId,
        );
      },
      deliver: (fetched, execution) async {
        InboundNotification? notification;
        final acked = await _handleRelayEnvelope(
          fetched,
          execution: execution,
          handle:
              ({
                required envelopeId,
                required fromPeerId,
                groupId,
                required timestampMs,
                required bytes,
              }) async {
                final outcome = await handle(
                  envelopeId: envelopeId,
                  fromPeerId: fromPeerId,
                  groupId: groupId,
                  timestampMs: timestampMs,
                  bytes: bytes,
                  execution: execution,
                );
                notification = outcome.notification;
                return outcome.durable;
              },
        );
        return InboundDeliveryOutcome(
          durable: acked,
          notification: acked ? notification : null,
        );
      },
      notify: notify,
    );
  }

  void resetBackoff() {
    _periodicEnabled = true;
    _emptyPollStreak = 0;
    _lastBatchDeferred = false;
    _retunePollTimer();
  }

  void stop() {
    _periodicEnabled = false;
    _foregroundEpoch++;
    _foregroundCancellation?.cancel();
    _pollTimer?.cancel();
    _pollTimer = null;
    _timerInterval = null;
    _emptyPollStreak = 0;
    _lastBatchDeferred = false;
  }

  Future<bool> _handleRelayEnvelope(
    RelayFetchedEnvelope fetchedEnvelope, {
    InboundExecution? execution,
    ReliableRelayEnvelopeHandler? handle,
    bool Function()? canContinue,
  }) async {
    execution?.check();
    if (canContinue?.call() == false) return false;
    final envelope = fetchedEnvelope.envelope;
    final groupId = envelope.groupId?.trim() ?? '';
    final recipients = envelope.recipients;
    if (execution != null &&
        (groupId.isEmpty
            ? envelope.to != _selfId
            : recipients?.contains(_selfId) != true)) {
      execution.diagnose(InboundDiagnostic.envelopeAuthenticationFailure);
      return false;
    }
    if (groupId.isNotEmpty && (recipients == null || recipients.isEmpty)) {
      _log('messageRelay:drop group signature metadata missing');
      return false;
    }
    final signaturePayload = groupId.isNotEmpty
        ? buildReliableGroupSignaturePayload(
            envelopeId: envelope.id,
            from: envelope.from,
            groupId: groupId,
            recipients: recipients!,
            timestampMs: envelope.timestampMs,
            ttlSeconds: envelope.ttlSeconds,
            payload: envelope.payload,
          )
        : _buildSignaturePayload(
            envelopeId: envelope.id,
            from: envelope.from,
            to: envelope.to,
            timestampMs: envelope.timestampMs,
            ttlSeconds: envelope.ttlSeconds,
            payload: envelope.payload,
          );

    final senderSigningKey = SimplePublicKey(
      envelope.senderSigningPublicKey,
      type: KeyPairType.ed25519,
    );

    final verified = await AppFileLogger.context.trace(
      DiagnosticEventCode.envelopeValidation,
      DiagnosticComponent.chat,
      DiagnosticStage.validation,
      () => _sessions.signatures.verify(
        signaturePayload,
        envelope.signature,
        senderSigningKey,
      ),
      outcome: (valid) =>
          valid ? DiagnosticResult.success : DiagnosticResult.failed,
      reason: (valid) => valid
          ? DiagnosticReason.none
          : DiagnosticReason.authenticationFailure,
    );
    execution?.check();

    if (!verified) {
      execution?.diagnose(InboundDiagnostic.envelopeAuthenticationFailure);
      _log('messageRelay:drop invalid signature');
      return false;
    }

    if (canContinue?.call() == false) return false;
    final shouldAck = await (handle ?? _handleReliableEnvelope)(
      envelopeId: envelope.id,
      fromPeerId: envelope.from,
      groupId: envelope.groupId,
      timestampMs: envelope.timestampMs,
      bytes: envelope.payload,
    );
    execution?.check(network: true);

    if (!shouldAck) {
      AppFileLogger.context.event(
        DiagnosticEventCode.relayAck,
        DiagnosticComponent.relay,
        DiagnosticStage.ack,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.deferred,
        retryable: true,
      );
      _log(
        'messageRelay:ack deferred id=${envelope.id} '
        'group=${envelope.groupId ?? ""}',
      );
      return false;
    }

    if (canContinue?.call() == false) return false;
    final ackTimestamp = DateTime.now().millisecondsSinceEpoch;
    final ackPayload = _buildAckSignaturePayload(
      id: envelope.id,
      from: _selfId,
      to: _selfId,
      timestampMs: ackTimestamp,
    );
    final ackSig = await _sessions.signatures.sign(
      ackPayload,
      _sessions.identity.signingKeyPair,
    );
    execution?.check(network: true);
    if (canContinue?.call() == false) return false;
    final ackSigningPub = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );
    final ack = RelayAck(
      id: envelope.id,
      from: _selfId,
      to: _selfId,
      timestampMs: ackTimestamp,
      signature: ackSig,
      senderSigningPublicKey: ackSigningPub,
    );
    try {
      final receipt = await AppFileLogger.context.trace(
        DiagnosticEventCode.relayAck,
        DiagnosticComponent.relay,
        DiagnosticStage.ack,
        () async => execution != null
            ? await (_relay as BoundedRelayPort).ackBounded(
                ack,
                execution,
                relayServers: fetchedEnvelope.relayServers,
              )
            : await _relay.ack(ack, relayServers: fetchedEnvelope.relayServers),
        outcome: (receipt) => receipt.failedServerUrls.isEmpty
            ? DiagnosticResult.success
            : DiagnosticResult.deferred,
        reason: (receipt) => receipt.failedServerUrls.isEmpty
            ? DiagnosticReason.none
            : DiagnosticReason.quorumNotReached,
      );
      _retainFailedAckReplicas(ack, receipt.failedServerUrls);
      if (execution != null && receipt.failedServerUrls.isNotEmpty) {
        return false;
      }
      if (receipt.failedServerUrls.isNotEmpty) {
        _log(
          'messageRelay:ack partial id=${envelope.id} '
          'failed=${receipt.failedServerUrls.join(',')}',
        );
      }
    } catch (error) {
      if (execution != null) {
        if (error is InboundStopped) rethrow;
        return false; // Retain cursor for durable ledger replay after ACK loss.
      }
      _retainFailedAckReplicas(ack, fetchedEnvelope.relayServers);
      if (error is InboundStopped || canContinue?.call() == false) return false;
      _log('messageRelay:ack deferred');
    }
    _log(
      'messageRelay:ack ok id=${envelope.id} group=${envelope.groupId ?? ""}',
    );
    return true;
  }

  Future<void> _retryPendingAcks(bool Function() canContinue) async {
    if (_pendingAcks.isEmpty) {
      return;
    }
    for (final pending in List<_PendingRelayAck>.from(_pendingAcks.values)) {
      if (!canContinue()) return;
      try {
        final receipt = await _relay.ack(
          pending.ack,
          relayServers: pending.relayServers,
        );
        _retainFailedAckReplicas(pending.ack, receipt.failedServerUrls);
      } catch (error, stack) {
        _log(
          'messageRelay:ack retry deferred id=${pending.ack.id} '
          'error=$error stack=$stack',
        );
      }
    }
  }

  void _retainFailedAckReplicas(RelayAck ack, Iterable<String> relayServers) {
    final failedServers =
        relayServers
            .map((server) => server.trim())
            .where((server) => server.isNotEmpty)
            .toSet()
            .toList(growable: false)
          ..sort();
    if (failedServers.isEmpty) {
      _pendingAcks.remove(ack.id);
      return;
    }
    _pendingAcks[ack.id] = _PendingRelayAck(
      ack: ack,
      relayServers: failedServers,
    );
  }

  void _retunePollTimer() {
    if (_isDisposed() ||
        !_foregroundAllowed ||
        !_periodicEnabled ||
        !_allowPeriodicPoll) {
      return;
    }
    final deferred = _deferredPollInterval;
    var interval = _emptyPollStreak >= 5
        ? _idlePollInterval
        : _activePollInterval;
    if (_emptyPollStreak >= 5 &&
        _lastBatchDeferred &&
        deferred != null &&
        deferred > interval) {
      interval = deferred;
    }
    if (_pollTimer?.isActive == true && _timerInterval == interval) return;
    _pollTimer?.cancel();
    _timerInterval = interval;
    _pollTimer = InboundExecution.withoutScope(
      () => Timer.periodic(
        interval,
        (_) => unawaited(AppFileLogger.newContext.run(poll)),
      ),
    );
  }
}

class _PendingRelayAck {
  const _PendingRelayAck({required this.ack, required this.relayServers});

  final RelayAck ack;
  final List<String> relayServers;
}
