// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../relay/relay_models.dart';
import 'inbound_execution.dart';
import '../runtime/structured_diagnostic.dart';

class InboundDeliveryOutcome {
  const InboundDeliveryOutcome({required this.durable, this.notification});
  final bool durable;
  final InboundNotification? notification;
}

typedef BoundedEnvelopeDelivery =
    Future<InboundDeliveryOutcome> Function(
      RelayFetchedEnvelope envelope,
      InboundExecution execution,
    );
typedef BoundedRelayFetch =
    Future<RelayFetchResult> Function(InboundExecution execution);

/// Thin application adapter. Relay/reliable owners perform validation, durable
/// handling and ACK. This layer neither decrypts nor writes its own journal.
/// A partial batch never advances a delivery cursor.
class BoundedInboundPipeline {
  BoundedInboundPipeline({
    required BoundedRelayFetch fetch,
    required BoundedEnvelopeDelivery deliver,
    required InboundNotificationSink notify,
    Future<void> Function(InboundExecution)? drainMedia,
  }) : _fetch = fetch,
       _deliver = deliver,
       _notify = notify,
       _drainMedia = drainMedia;
  final BoundedRelayFetch _fetch;
  final BoundedEnvelopeDelivery _deliver;
  final InboundNotificationSink _notify;
  final Future<void> Function(InboundExecution)? _drainMedia;
  Future<void>? _active;
  bool _running = false;
  Completer<void>? _idle;
  bool get isBusy => _running || _active != null;

  Future<void> waitForIdle() async => await _idle?.future;

  Future<InboundRunResult> run(
    InboundExecution execution,
  ) => execution.diagnostic.trace(
    DiagnosticEventCode.inboundBatch,
    DiagnosticComponent.nse,
    DiagnosticStage.operation,
    () async {
      if (!execution.limits.isValid) {
        return const InboundRunResult(InboundRunStatus.fatalConfigurationError);
      }
      if (_running || _active != null) {
        return const InboundRunResult(InboundRunStatus.retryRequired);
      }
      _running = true;
      final idle = _idle = Completer<void>();
      var handled = 0;
      var admittedBytes = 0;
      var attempted = 0;
      var deferred = false;
      InboundRunResult result(InboundRunStatus status) => InboundRunResult(
        status,
        handled: handled,
        bytes: execution.receivedBytes,
      );
      // Keep the underlying operation registered after a timed-out wait. Another
      // consumer must not enter until its late SQL/crypto completion has settled.
      Future<T> owned<T>(Future<T> Function() operation) {
        final work = Future<T>.sync(operation);
        final settled = work.then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            // The original work future reports this failure to execution.wait.
          },
        );
        _active = settled;
        settled.then((_) {
          if (identical(_active, settled)) _active = null;
        });
        return work;
      }

      try {
        final batch = await execution.wait(
          () => owned(
            () => execution.diagnostic.trace(
              DiagnosticEventCode.relayFetch,
              DiagnosticComponent.relay,
              DiagnosticStage.download,
              () => _fetch(execution),
              outcome: (batch) => batch.hadSuccessfulServer
                  ? DiagnosticResult.success
                  : DiagnosticResult.deferred,
              reason: (batch) => batch.hadSuccessfulServer
                  ? DiagnosticReason.none
                  : DiagnosticReason.relayUnavailable,
            ),
          ),
          network: true,
        );
        if (batch.allServersUnavailable || !batch.hadSuccessfulServer) {
          return result(InboundRunStatus.networkUnavailable);
        }
        for (final envelope in batch.fetchedMessages) {
          execution.check();
          final size = envelope.envelope.payload.length;
          if (attempted >= execution.limits.maxMessages ||
              size > execution.limits.maxBytes - admittedBytes) {
            return result(InboundRunStatus.partial);
          }
          admittedBytes += size;
          attempted++;
          InboundDeliveryOutcome outcome;
          try {
            outcome = await execution.wait(
              () => owned(() => _deliver(envelope, execution)),
            );
          } on InboundStopped catch (stopped) {
            if (stopped.status != InboundRunStatus.retryRequired ||
                !const {
                  DiagnosticReason.decryptDeferred,
                  DiagnosticReason.groupKeyUnavailable,
                  DiagnosticReason.mediaDeferred,
                  DiagnosticReason.inboundDispatchIgnored,
                  DiagnosticReason.inboundGroupKeyRequestDeferred,
                  DiagnosticReason.inboundGroupKeyAckDeferred,
                  DiagnosticReason.inboundGroupMembershipDenied,
                }.contains(stopped.diagnosticReason)) {
              rethrow;
            }
            execution.check();
            deferred = true;
            execution.diagnostic.event(
              DiagnosticEventCode.inboundBatch,
              DiagnosticComponent.nse,
              DiagnosticStage.dispatch,
              DiagnosticResult.deferred,
              reason: stopped.diagnosticReason,
              checkpoint: DiagnosticCheckpoint.inboundEnvelopeDeferred,
              count: attempted,
              retryable: true,
            );
            continue;
          }
          if (!outcome.durable) {
            deferred = true;
            execution.diagnostic.event(
              DiagnosticEventCode.inboundBatch,
              DiagnosticComponent.nse,
              DiagnosticStage.dispatch,
              DiagnosticResult.deferred,
              reason: DiagnosticReason.retryRequired,
              checkpoint: DiagnosticCheckpoint.inboundEnvelopeDeferred,
              count: attempted,
              retryable: true,
            );
            continue;
          }
          handled++;
          if (outcome.notification case final notification?) {
            await execution.wait(
              () => owned(
                () => execution.diagnostic.trace(
                  DiagnosticEventCode.notificationPresentation,
                  DiagnosticComponent.nse,
                  DiagnosticStage.notification,
                  () => _notify(notification),
                ),
              ),
            );
          }
        }
        if (!deferred &&
            _drainMedia != null &&
            execution.limits.maxBlobBytes > 0) {
          await execution.wait(() => owned(() => _drainMedia(execution)));
        }
        return result(
          deferred
              ? InboundRunStatus.retryRequired
              : InboundRunStatus.completed,
        );
      } on InboundStopped catch (stopped) {
        execution.stop(stopped.status);
        return result(stopped.status);
      } catch (error) {
        execution.diagnostic.event(
          DiagnosticEventCode.inboundDiagnostic,
          DiagnosticComponent.nse,
          DiagnosticStage.operation,
          DiagnosticResult.deferred,
          reason: classifyDiagnosticError(error),
          retryable: true,
        );
        // Unknown port failures are retryable, with no exception data escaping.
        execution.stop(InboundRunStatus.retryRequired);
        return result(InboundRunStatus.retryRequired);
      } finally {
        _running = false;
        final active = _active;
        if (active == null) {
          idle.complete();
        } else {
          active.then((_) => idle.complete());
        }
      }
    },
    outcome: (result) => inboundStatusResult(result.status),
    reason: (result) => inboundStatusReason(result.status),
  );
}
