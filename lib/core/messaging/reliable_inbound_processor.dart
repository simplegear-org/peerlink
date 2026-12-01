// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import 'dart:convert';
import 'reliable_envelope_retention.dart';
import 'dart:typed_data';

import '../overlay/message_cache.dart';
import 'reliable_messaging_service.dart';
import 'inbound_execution.dart';

enum ReliableInboundEnvelopeType {
  plainMessage,
  secureMessage,
  handshakeInit,
  handshakeResponse,
}

enum ReliableInboundReplayDecision { deliver, acknowledgeDuplicate, defer }

typedef ReliableEnvelopeDelivery =
    Future<bool> Function(ReliableMessageEnvelope envelope);
typedef ReliablePeerIdentityBundleHandler =
    Future<bool> Function(String peerId, Map<String, dynamic> bundle);
typedef ReliableDurableReplayLookup = Future<bool> Function(String envelopeId);
typedef ReliableDurableReplayCommit = Future<void> Function(String envelopeId);

class ReliableInboundProcessor {
  final MessageCache _replayCache;
  final Duration _maxFutureClockSkew;
  final Future<void> Function(String fromPeerId, Uint8List payload)
  _handleHandshakeInit;
  final Future<void> Function(String fromPeerId, Uint8List payload)
  _handleHandshakeResponse;
  final Future<bool> Function(String peerId) _ensureSessionForPeer;
  final Future<bool> Function(String peerId)? _ensureBoundedSessionForPeer;
  final bool Function(String peerId) _hasSession;
  final Future<void> Function(String peerId) _sendHandshakeInit;
  final bool Function(String peerId) _markHandshakeInFlight;
  final void Function(String peerId) _clearHandshakeInFlight;
  final Future<Uint8List> Function(String peerId, Uint8List encryptedPayload)
  _decrypt;
  final ReliablePeerIdentityBundleHandler _handlePeerIdentityBundle;
  final ReliableEnvelopeDelivery _deliverIncomingEnvelope;
  final void Function(String message) _log;
  final ReliableDurableReplayLookup _isDurablyDelivered;
  final ReliableDurableReplayCommit _markDurablyDelivered;
  final Future<bool> Function(String id)? _claimDurablyDelivered;
  final Map<String, List<_PendingSecureInbound>> _pendingSecureInbound = {};

  ReliableInboundProcessor({
    required MessageCache replayCache,
    required Duration maxFutureClockSkew,
    required Future<void> Function(String fromPeerId, Uint8List payload)
    handleHandshakeInit,
    required Future<void> Function(String fromPeerId, Uint8List payload)
    handleHandshakeResponse,
    required Future<bool> Function(String peerId) ensureSessionForPeer,
    Future<bool> Function(String peerId)? ensureBoundedSessionForPeer,
    required bool Function(String peerId) hasSession,
    required Future<void> Function(String peerId) sendHandshakeInit,
    required bool Function(String peerId) markHandshakeInFlight,
    required void Function(String peerId) clearHandshakeInFlight,
    required Future<Uint8List> Function(
      String peerId,
      Uint8List encryptedPayload,
    )
    decrypt,
    required ReliablePeerIdentityBundleHandler handlePeerIdentityBundle,
    required ReliableEnvelopeDelivery deliverIncomingEnvelope,
    required void Function(String message) log,
    required ReliableDurableReplayLookup isDurablyDelivered,
    required ReliableDurableReplayCommit markDurablyDelivered,
    Future<bool> Function(String id)? claimDurablyDelivered,
  }) : _replayCache = replayCache,
       _maxFutureClockSkew = maxFutureClockSkew,
       _handleHandshakeInit = handleHandshakeInit,
       _handleHandshakeResponse = handleHandshakeResponse,
       _ensureSessionForPeer = ensureSessionForPeer,
       _ensureBoundedSessionForPeer = ensureBoundedSessionForPeer,
       _hasSession = hasSession,
       _sendHandshakeInit = sendHandshakeInit,
       _markHandshakeInFlight = markHandshakeInFlight,
       _clearHandshakeInFlight = clearHandshakeInFlight,
       _decrypt = decrypt,
       _handlePeerIdentityBundle = handlePeerIdentityBundle,
       _deliverIncomingEnvelope = deliverIncomingEnvelope,
       _log = log,
       _isDurablyDelivered = isDurablyDelivered,
       _markDurablyDelivered = markDurablyDelivered,
       _claimDurablyDelivered = claimDurablyDelivered;

  Future<bool> handleReliableEnvelope({
    required String envelopeId,
    required String fromPeerId,
    String? groupId,
    required int timestampMs,
    required Uint8List bytes,
    InboundExecution? execution,
    ReliableEnvelopeDelivery? delivery,
    void Function()? onNewDurableDelivery,
  }) async {
    execution?.check();
    final decoded = jsonDecode(utf8.decode(bytes));

    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Reliable envelope must be a JSON object');
    }

    final id = decoded['id'];
    final typeRaw = decoded['type'];
    final ts = decoded['ts'];
    final payloadBase64 = decoded['payload'];

    if (id is! String ||
        typeRaw is! String ||
        ts is! int ||
        payloadBase64 is! String) {
      throw const FormatException(
        'Reliable envelope has invalid required fields',
      );
    }

    final type = _parseType(typeRaw);
    _log('recv:envelope type=${type.name} from=$fromPeerId id=$id');
    final identityBundle = decoded['senderIdentityBundleV3'];
    if (identityBundle is Map) {
      final accepted = await _handlePeerIdentityBundle(
        fromPeerId,
        Map<String, dynamic>.from(identityBundle),
      );
      _log(
        'recv:identity-bundle peer=$fromPeerId accepted=$accepted '
        'id=$id',
      );
    }
    execution?.check();
    final payloadBytes = Uint8List.fromList(base64Decode(payloadBase64));

    switch (type) {
      case ReliableInboundEnvelopeType.plainMessage:
        final replayDecision = await _validateReplayWindow(id, ts);
        if (replayDecision ==
            ReliableInboundReplayDecision.acknowledgeDuplicate) {
          return true;
        }
        if (replayDecision == ReliableInboundReplayDecision.defer) {
          return false;
        }
        return _handlePlainMessage(
          onNewDurableDelivery: onNewDurableDelivery,
          execution: execution,
          delivery: delivery,
          id: id,
          fromPeerId: fromPeerId,
          groupId: groupId,
          timestampMs: ts,
          plainPayload: payloadBytes,
        );
      case ReliableInboundEnvelopeType.handshakeInit:
        if (execution != null) return false;
        execution?.check(network: true);
        await _handleHandshakeInit(fromPeerId, payloadBytes);
        return true;
      case ReliableInboundEnvelopeType.handshakeResponse:
        if (execution != null) return false;
        execution?.check(network: true);
        await _handleHandshakeResponse(fromPeerId, payloadBytes);
        return true;
      case ReliableInboundEnvelopeType.secureMessage:
        final replayDecision = await _validateReplayWindow(id, ts);
        if (replayDecision ==
            ReliableInboundReplayDecision.acknowledgeDuplicate) {
          return true;
        }
        if (replayDecision == ReliableInboundReplayDecision.defer) {
          return false;
        }
        return _handleSecureMessage(
          onNewDurableDelivery: onNewDurableDelivery,
          execution: execution,
          delivery: delivery,
          id: id,
          fromPeerId: fromPeerId,
          groupId: groupId,
          timestampMs: ts,
          encryptedPayload: payloadBytes,
        );
    }
  }

  Future<void> flushPendingSecureInbound(String peerId) async {
    if (!_hasSession(peerId)) {
      return;
    }
    final queue = _pendingSecureInbound.remove(peerId);
    if (queue == null || queue.isEmpty) {
      return;
    }
    _log('recv:secure flush pending peer=$peerId count=${queue.length}');
    for (final item in queue) {
      try {
        await _handleSecureMessage(
          id: item.id,
          fromPeerId: peerId,
          timestampMs: item.timestampMs,
          encryptedPayload: item.encryptedPayload,
        );
      } catch (error) {
        _log(
          'recv:secure pending drop id=${item.id} peer=$peerId error=$error',
        );
      }
    }
  }

  ReliableInboundEnvelopeType _parseType(String rawType) {
    return ReliableInboundEnvelopeType.values.firstWhere(
      (value) => value.name == rawType,
      orElse: () {
        throw FormatException('Unknown reliable envelope type: $rawType');
      },
    );
  }

  Future<bool> _handleSecureMessage({
    required String id,
    required String fromPeerId,
    String? groupId,
    required int timestampMs,
    required Uint8List encryptedPayload,
    InboundExecution? execution,
    ReliableEnvelopeDelivery? delivery,
    void Function()? onNewDurableDelivery,
  }) async {
    execution?.check();
    final sessionReady = execution == null
        ? await _ensureSessionForPeer(fromPeerId)
        : await (_ensureBoundedSessionForPeer?.call(fromPeerId) ??
              Future.value(false));
    if (!sessionReady) {
      // Bounded receive leaves the encrypted copy at Relay; no volatile queue
      // or handshake work may escape the request lifetime.
      if (execution != null) {
        execution.diagnose(InboundDiagnostic.decryptDeferred);
        return false;
      }
      final queue = _pendingSecureInbound.putIfAbsent(
        fromPeerId,
        () => <_PendingSecureInbound>[],
      );
      if (!queue.any((item) => item.id == id)) {
        queue.add(
          _PendingSecureInbound(
            id: id,
            timestampMs: timestampMs,
            encryptedPayload: Uint8List.fromList(encryptedPayload),
          ),
        );
        if (queue.length > 200) {
          queue.removeAt(0);
          _log('recv:secure pending queue trim peer=$fromPeerId');
        }
      }
      _log(
        'recv:secure queued id=$id peer=$fromPeerId reason=session not established',
      );
      if (_markHandshakeInFlight(fromPeerId)) {
        try {
          await _sendHandshakeInit(fromPeerId);
        } catch (error) {
          _clearHandshakeInFlight(fromPeerId);
          _log(
            'recv:secure handshake init failed peer=$fromPeerId error=$error',
          );
        }
      }
      return false;
    }

    execution?.check();
    Uint8List decrypted;
    try {
      decrypted = await AppFileLogger.context.trace(
        DiagnosticEventCode.messageDecrypt,
        DiagnosticComponent.chat,
        DiagnosticStage.decrypt,
        () => _decrypt(fromPeerId, encryptedPayload),
      );
    } catch (_) {
      execution?.diagnose(InboundDiagnostic.decryptDeferred);
      rethrow;
    }
    execution?.check();
    final decodedPayload = jsonDecode(utf8.decode(decrypted));

    if (decodedPayload is! Map<String, dynamic>) {
      throw const FormatException(
        'Secure message payload must be a JSON object',
      );
    }

    if (groupId != null && requiresSecureKeyControl(decodedPayload)) {
      return false;
    }
    final envelope = ReliableMessageEnvelope(
      id: id,
      fromPeerId: fromPeerId,
      groupId: groupId,
      timestampMs: timestampMs,
      payload: decodedPayload,
    );

    execution?.check();
    final delivered = await AppFileLogger.context.trace(
      DiagnosticEventCode.chatDurableCommit,
      DiagnosticComponent.chat,
      DiagnosticStage.chatCommit,
      () => (delivery ?? _deliverIncomingEnvelope)(envelope),
      outcome: (durable) =>
          durable ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (durable) =>
          durable ? DiagnosticReason.none : DiagnosticReason.deferred,
    );
    if (delivered) {
      execution?.check();
      final first = await _commitDelivered(id, execution);
      _replayCache.store(id);
      if (first) onNewDurableDelivery?.call();
    }
    return delivered;
  }

  Future<bool> _handlePlainMessage({
    required String id,
    required String fromPeerId,
    String? groupId,
    required int timestampMs,
    required Uint8List plainPayload,
    InboundExecution? execution,
    ReliableEnvelopeDelivery? delivery,
    void Function()? onNewDurableDelivery,
  }) async {
    final decodedPayload = jsonDecode(utf8.decode(plainPayload));

    if (decodedPayload is! Map<String, dynamic>) {
      throw const FormatException(
        'Plain message payload must be a JSON object',
      );
    }
    if (requiresSecureKeyControl(decodedPayload)) return false;

    final envelope = ReliableMessageEnvelope(
      id: id,
      fromPeerId: fromPeerId,
      groupId: groupId,
      timestampMs: timestampMs,
      payload: decodedPayload,
    );

    execution?.check();
    final delivered = await AppFileLogger.context.trace(
      DiagnosticEventCode.chatDurableCommit,
      DiagnosticComponent.chat,
      DiagnosticStage.chatCommit,
      () => (delivery ?? _deliverIncomingEnvelope)(envelope),
      outcome: (durable) =>
          durable ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (durable) =>
          durable ? DiagnosticReason.none : DiagnosticReason.deferred,
    );
    if (delivered) {
      execution?.check();
      final first = await _commitDelivered(id, execution);
      _replayCache.store(id);
      if (first) onNewDurableDelivery?.call();
    }
    return delivered;
  }

  Future<bool> _commitDelivered(String id, InboundExecution? execution) async {
    try {
      if (execution != null && _claimDurablyDelivered != null) {
        return await AppFileLogger.context.trace(
          DiagnosticEventCode.ledgerCommit,
          DiagnosticComponent.storage,
          DiagnosticStage.ledgerCommit,
          () => _claimDurablyDelivered(id),
        );
      }
      await AppFileLogger.context.trace(
        DiagnosticEventCode.ledgerCommit,
        DiagnosticComponent.storage,
        DiagnosticStage.ledgerCommit,
        () => _markDurablyDelivered(id),
      );
      return true;
    } catch (_) {
      if (execution != null) {
        throw const InboundStopped(InboundRunStatus.storageUnavailable);
      }
      rethrow;
    }
  }

  Future<ReliableInboundReplayDecision> _validateReplayWindow(
    String id,
    int timestampMs,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final futureDelta = timestampMs - now;

    if (futureDelta > _maxFutureClockSkew.inMilliseconds) {
      _log('recv:drop timestamp too far in future id=$id deltaMs=$futureDelta');
      return ReliableInboundReplayDecision.defer;
    }

    if (_replayCache.contains(id) || await _isDurablyDelivered(id)) {
      _log('recv:drop replay detected id=$id');
      return ReliableInboundReplayDecision.acknowledgeDuplicate;
    }

    return ReliableInboundReplayDecision.deliver;
  }
}

class _PendingSecureInbound {
  final String id;
  final int timestampMs;
  final Uint8List encryptedPayload;

  _PendingSecureInbound({
    required this.id,
    required this.timestampMs,
    required this.encryptedPayload,
  });
}
