// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../runtime/structured_diagnostic.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'dart:typed_data';

import 'reliable_codec.dart';
import 'reliable_envelope_retention.dart';
import 'reliable_delivery_exception.dart';
import 'reliable_inbound_processor.dart';
import 'bounded_inbound_pipeline.dart';
import 'inbound_execution.dart';
import 'reliable_operation_id.dart';
import 'reliable_pending_operation_store.dart';
import 'reliable_relay_poll_controller.dart';
import 'reliable_retry_scheduler.dart';
import 'reliable_session_controller.dart';
import '../overlay/message_cache.dart';
import '../relay/relay_client.dart';
import '../relay/relay_models.dart';
import '../relay/peer_relay_directory.dart';
import '../runtime/storage_service.dart';
import '../security/session_manager.dart';

abstract interface class ReliableDeliveryLedger {
  Future<bool> contains(String envelopeId);
  Future<void> markDelivered(String envelopeId);
}

/// Optional atomic claim in the existing ledger, never a separate journal.
abstract interface class ReliableAtomicDeliveryLedger
    implements ReliableDeliveryLedger {
  Future<bool> markDeliveredIfAbsent(String envelopeId);
}

/// Envelope надежного уровня, доставляемый в chat-сервис.
class ReliableMessageEnvelope {
  final String id;
  final String fromPeerId;
  final String? groupId;
  final int timestampMs;
  final Map<String, dynamic> payload;

  ReliableMessageEnvelope({
    required this.id,
    required this.fromPeerId,
    this.groupId,
    required this.timestampMs,
    required this.payload,
  });
}

typedef ReliableIncomingHandler =
    FutureOr<bool> Function(ReliableMessageEnvelope envelope);

enum MessagingTargetKind { direct, group }

enum RelayBlobScopeKind { direct, group }

enum _SendAttemptResult { sent, deferred }

class ReliableSendReceipt {
  final bool sent;
  final List<String> relayServers;
  final RelayWriteReceipt? relayWriteReceipt;

  const ReliableSendReceipt({
    required this.sent,
    required this.relayServers,
    this.relayWriteReceipt,
  });

  static const empty = ReliableSendReceipt(
    sent: false,
    relayServers: <String>[],
  );
}

/// A group-key control accepted by Relay quorum.
class AcceptedGroupKeyControl {
  AcceptedGroupKeyControl({
    required this.recipient,
    required this.groupId,
    required this.version,
    required Iterable<String> relayServers,
  }) : relayServers = List.unmodifiable(relayServers);

  final String recipient;
  final String groupId;
  final int version;
  final List<String> relayServers;
}

class _SendAttempt {
  final _SendAttemptResult result;
  final ReliableSendReceipt receipt;

  const _SendAttempt._({required this.result, required this.receipt});

  factory _SendAttempt.sent(ReliableSendReceipt receipt) {
    return _SendAttempt._(result: _SendAttemptResult.sent, receipt: receipt);
  }

  factory _SendAttempt.deferred() {
    return const _SendAttempt._(
      result: _SendAttemptResult.deferred,
      receipt: ReliableSendReceipt.empty,
    );
  }
}

class _GroupPublicationRejected implements Exception, DiagnosticFailure {
  const _GroupPublicationRejected();

  @override
  DiagnosticReason get diagnosticReason =>
      DiagnosticReason.groupKeyRepairMembershipChanged;
}

class ReliableMessagingService {
  Future<List<Map<String, dynamic>>> issueGroupAdminDelegations({
    required String groupId,
    required String ownerPeerId,
    required List<String> adminPeerIds,
    required int delegationVersion,
  }) async {
    if (_selfId != ownerPeerId) {
      throw StateError('Only group owner can issue admin delegations');
    }
    final issuedAtMs = DateTime.now().millisecondsSinceEpoch;
    final signingPub = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );
    final protectedPeerIds = <String>{ownerPeerId, ...adminPeerIds}.toList()
      ..sort();
    final cached = _issuedGroupAdminDelegationsByGroupId[groupId];
    final result = <Map<String, dynamic>>[];
    for (final adminPeerId in adminPeerIds) {
      // Relay compares the exact signed token. Keep valid tokens for unchanged roles.
      final previous = cached?.version == delegationVersion
          ? cached!.tokens
                .where((t) => t['adminPeerId'] == adminPeerId)
                .firstOrNull
          : null;
      if (previous != null &&
          previous['expiresAtMs'] is int &&
          (previous['expiresAtMs'] as int) > issuedAtMs &&
          previous['ownerSigningPub'] == base64Encode(signingPub) &&
          previous['protectedPeerIds'] is List &&
          (previous['protectedPeerIds'] as List).length ==
              protectedPeerIds.length &&
          protectedPeerIds.every(
            (previous['protectedPeerIds'] as List).contains,
          )) {
        result.add(Map<String, dynamic>.from(previous));
        continue;
      }
      final expiresAtMs = issuedAtMs + _groupAdminDelegationTtl.inMilliseconds;
      final signature = await _sessions.signatures.sign(
        buildReliableGroupAdminDelegationPayload(
          groupId: groupId,
          adminPeerId: adminPeerId,
          permissions: const <String>['members:add', 'members:remove'],
          expiresAtMs: expiresAtMs,
          delegationVersion: delegationVersion,
          protectedPeerIds: protectedPeerIds,
        ),
        _sessions.identity.signingKeyPair,
      );
      result.add(<String, dynamic>{
        'version': 1,
        'groupId': groupId,
        'adminPeerId': adminPeerId,
        'permissions': const <String>['members:add', 'members:remove'],
        'expiresAtMs': expiresAtMs,
        'delegationVersion': delegationVersion,
        'protectedPeerIds': protectedPeerIds,
        'ownerSigningPub': base64Encode(signingPub),
        'ownerSig': base64Encode(signature),
      });
    }
    _issuedGroupAdminDelegationsByGroupId[groupId] = (
      version: delegationVersion,
      tokens: result
          .map((token) => Map<String, dynamic>.from(token))
          .toList(growable: false),
    );
    await _persistIssuedGroupAdminDelegations();
    return result;
  }

  static const Duration _activePollInterval = Duration(seconds: 2);
  static const Duration _idlePollInterval = Duration(seconds: 5);
  static const Duration _prekeyPublishTtl = Duration(days: 30);
  static const Duration _groupAdminDelegationTtl = Duration(days: 999);
  static const String _pendingOperationsStateKey =
      'reliable.pending_operations.v1';
  static const String _issuedGroupAdminDelegationsStateKey =
      'reliable.group_admin_delegations.v1';
  static const String _relayCursorStateKeyPrefix = 'reliable.relay_cursor.v1.';
  static const String _deliveredEnvelopeIdsStateKey =
      'reliable.delivered_envelopes.v1';
  static const int _deliveredEnvelopeIdsLimit = 5000;

  final RelayClient _relay;
  final PeerRelayDirectory? _peerRelayDirectory;
  final SessionManager _sessions;
  final String _selfId;
  final Duration _maxFutureClockSkew;
  final bool _encryptionEnabled;
  final bool _allowAutomaticWork;
  final ApplicationStateBox? _stateBox;
  final ReliableDeliveryLedger? _deliveryLedger;

  final MessageCache _replayCache = MessageCache();
  final Map<String, List<Map<String, dynamic>>> _pendingMessages = {};
  final Map<String, ({int version, List<Map<String, dynamic>> tokens})>
  _issuedGroupAdminDelegationsByGroupId =
      <String, ({int version, List<Map<String, dynamic>> tokens})>{};
  late final ReliableInboundProcessor _inboundProcessor;
  late final ReliablePendingOperationStore _pendingOperationStore;
  late final ReliableRelayCatchUp _relayCatchUp;
  late final ReliableRetryScheduler _pendingOperationRetryScheduler;
  late final ReliableSessionController _sessionController;
  int _logSeq = 0;
  bool _messageRelayEnabled = false;
  bool _disposed = false;
  Future<void>? _prekeyPublishInFlight;

  final _incomingController =
      StreamController<ReliableMessageEnvelope>.broadcast();
  final _errorController = StreamController<Object>.broadcast();
  final _sendStatusController =
      StreamController<ReliableSendStatus>.broadcast();

  Stream<ReliableMessageEnvelope> get onMessage => _incomingController.stream;
  Stream<Object> get onError => _errorController.stream;
  Stream<ReliableSendStatus> get onSendStatus => _sendStatusController.stream;
  String get selfId => _selfId;
  ReliableIncomingHandler? _incomingHandler;
  bool Function()? _inboundReadyProvider;

  void setIncomingHandler(ReliableIncomingHandler? handler) {
    _incomingHandler = handler;
  }

  void setInboundReadyProvider(bool Function()? provider) {
    _inboundReadyProvider = provider;
  }

  Future<Uint8List> encryptForPeer(String peerId, Uint8List plainBytes) async {
    if (!_encryptionEnabled) {
      return plainBytes;
    }
    if (!await _sessionController.ensureSessionForPeer(peerId)) {
      throw Exception('Session not established');
    }
    return _sessions.encrypt(peerId, plainBytes);
  }

  Future<Uint8List> decryptFromPeer(
    String peerId,
    Uint8List encryptedBytes,
  ) async {
    if (!_encryptionEnabled) {
      return encryptedBytes;
    }
    if (!await _sessionController.ensureSessionForPeer(peerId)) {
      throw Exception('Session not established');
    }
    return _sessions.decrypt(peerId, encryptedBytes);
  }

  /// Existing-only crypto for admitted media. Never starts a handshake/prekey
  /// network workflow and never inherits the foreground plaintext fallback.
  Future<Uint8List> decryptFromPeerBounded(
    String peerId,
    Uint8List encryptedBytes,
    InboundExecution execution,
  ) async {
    execution.check();
    if (!_encryptionEnabled) {
      throw const InboundStopped(InboundRunStatus.fatalConfigurationError);
    }
    if (!await _sessions.establishOfflineSession(peerId)) {
      throw const InboundStopped(InboundRunStatus.retryRequired);
    }
    execution.check();
    final plain = await _sessions.decrypt(peerId, encryptedBytes);
    execution.check();
    return plain;
  }

  /// A fresh bounded-only owner can configure transport without starting the
  /// foreground poll/prekey/outbox schedulers. This does not cancel admitted IO.
  void configureRelayServers(
    List<String> servers, {
    bool startBackgroundWork = true,
  }) {
    _relay.configureServers(servers);
    _messageRelayEnabled = servers.isNotEmpty;
    if (_messageRelayEnabled && startBackgroundWork && _allowAutomaticWork) {
      _relayCatchUp.resetBackoff();
      unawaited(_publishPrekeyBundle());
      if (!_pendingOperationStore.isEmpty) {
        _pendingOperationRetryScheduler.schedule();
      }
    } else {
      _relayCatchUp.stop();
    }
    _log(
      'relay configured enabled=$_messageRelayEnabled servers=${servers.length}',
    );
  }

  /// Подготавливает надежный messaging-пайплайн поверх relay transport.
  ReliableMessagingService(
    this._relay,
    this._sessions,
    this._selfId, {
    Duration maxClockSkew = const Duration(minutes: 2),
    bool enableEncryption = true,
    bool allowAutomaticWork = true,
    ApplicationStateBox? stateBox,
    ReliableDeliveryLedger? deliveryLedger,
    PeerRelayDirectory? peerRelayDirectory,
    this.groupTransportAdmission,
    this.supportsLongRelayRetention,
  }) : _maxFutureClockSkew = maxClockSkew,
       _encryptionEnabled = enableEncryption,
       _allowAutomaticWork = allowAutomaticWork,
       _stateBox = stateBox,
       _deliveryLedger = deliveryLedger,
       _peerRelayDirectory = peerRelayDirectory {
    _sessionController = ReliableSessionController(
      relay: _relay,
      sessions: _sessions,
      isDisposed: () => _disposed,
      isRelayEnabled: () => _messageRelayEnabled,
      flushPendingMessages: _flushPending,
      flushPendingSecureInbound: _flushPendingSecureInbound,
      sendControlEnvelope:
          ({
            required String peerId,
            required ReliableEnvelopeType type,
            required Uint8List payload,
          }) {
            return _sendControlEnvelope(
              peerId: peerId,
              type: type,
              payload: payload,
            );
          },
      log: _log,
    );
    _inboundProcessor = ReliableInboundProcessor(
      replayCache: _replayCache,
      maxFutureClockSkew: _maxFutureClockSkew,
      handleHandshakeInit: _sessionController.handleHandshakeInit,
      handleHandshakeResponse: _sessionController.handleHandshakeResponse,
      ensureSessionForPeer: _sessionController.ensureSessionForPeer,
      ensureBoundedSessionForPeer: _sessions.establishOfflineSession,
      hasSession: _sessionController.hasSession,
      sendHandshakeInit: _sessionController.sendHandshakeInit,
      markHandshakeInFlight: _sessionController.markHandshakeInFlight,
      clearHandshakeInFlight: _sessionController.clearHandshakeInFlight,
      decrypt: _sessions.decrypt,
      handlePeerIdentityBundle: (peerId, bundle) {
        return _sessions.trustPeerIdentityBundleV3(
          bundle,
          expectedPeerId: peerId,
        );
      },
      deliverIncomingEnvelope: _deliverIncomingEnvelope,
      log: _log,
      isDurablyDelivered: _isEnvelopeDurablyDelivered,
      markDurablyDelivered: _markEnvelopeDurablyDelivered,
      claimDurablyDelivered: (id) async {
        final ledger = _deliveryLedger;
        if (ledger is ReliableAtomicDeliveryLedger) {
          return ledger.markDeliveredIfAbsent(id);
        }
        await _markEnvelopeDurablyDelivered(id);
        return true;
      },
    );
    _pendingOperationStore = ReliablePendingOperationStore(
      stateBox: _stateBox,
      stateKey: _pendingOperationsStateKey,
      log: _log,
    );
    _relayCatchUp = ReliableRelayCatchUp(
      relay: _relay,
      sessions: _sessions,
      selfId: _selfId,
      activePollInterval: _activePollInterval,
      idlePollInterval: _idlePollInterval,
      deferredPollInterval: Platform.isIOS ? const Duration(seconds: 30) : null,
      allowPeriodicPoll: _allowAutomaticWork,
      isDisposed: () => _disposed,
      isRelayEnabled: () => _messageRelayEnabled,
      isInboundReady: () => _inboundReadyProvider?.call() ?? true,
      buildSignaturePayload: buildReliableSignaturePayload,
      buildAckSignaturePayload: buildReliableAckSignaturePayload,
      handleReliableEnvelope: _handleReliableEnvelope,
      log: _log,
      loadCommittedCursor: _loadCommittedRelayCursor,
      commitCursor: _persistCommittedRelayCursor,
    );
    _pendingOperationRetryScheduler = ReliableRetryScheduler(
      isDisposed: () => _disposed,
      isRelayEnabled: () => _messageRelayEnabled,
      hasPendingOperations: () => !_pendingOperationStore.isEmpty,
      pendingOperations: _pendingOperationStore.snapshot,
      removeOperation: _pendingOperationStore.remove,
      removeCurrentKeyOperation: (operation) => _serializeKeyControl(() async {
        if (_pendingOperationStore.isCurrent(operation)) {
          await _pendingOperationStore.remove(operation.operationId);
        }
      }),
      persistOperations: _pendingOperationStore.persist,
      retryOperation: _retryPendingOperation,
      onError: (operation, error) {
        if (operation.isKeyDelivery) return;
        _log(
          'pending:retry failed op=${operation.kind.name} '
          'id=${operation.operationId} error=$error',
        );
      },
      onGiveUp: _handlePendingOperationGiveUp,
      log: _log,
    );
    if (!_allowAutomaticWork) {
      _pendingOperationRetryScheduler.setAutomatic(false);
    }
  }

  String get _relayCursorStateKey => '$_relayCursorStateKeyPrefix$_selfId';

  Future<String?> _loadCommittedRelayCursor() async {
    final raw = _stateBox?.get(_relayCursorStateKey);
    return raw is String && raw.trim().isNotEmpty ? raw.trim() : null;
  }

  Future<void> _persistCommittedRelayCursor(String? cursor) async {
    final box = _stateBox;
    if (box == null) {
      return;
    }
    final normalized = cursor?.trim();
    if (normalized == null || normalized.isEmpty) {
      await box.delete(_relayCursorStateKey);
      return;
    }
    await box.put(_relayCursorStateKey, normalized);
  }

  Future<bool> _isEnvelopeDurablyDelivered(String envelopeId) async {
    final deliveryLedger = _deliveryLedger;
    if (deliveryLedger != null) {
      return deliveryLedger.contains(envelopeId);
    }
    final raw = _stateBox?.get(_deliveredEnvelopeIdsStateKey);
    return raw is List && raw.whereType<String>().contains(envelopeId);
  }

  Future<void> _markEnvelopeDurablyDelivered(String envelopeId) async {
    final deliveryLedger = _deliveryLedger;
    if (deliveryLedger != null) {
      await deliveryLedger.markDelivered(envelopeId);
      return;
    }
    final box = _stateBox;
    if (box == null) {
      return;
    }
    final ids = (box.get(_deliveredEnvelopeIdsStateKey) as List? ?? const [])
        .whereType<String>()
        .toSet()
        .toList(growable: false);
    if (ids.contains(envelopeId)) {
      return;
    }
    final next = <String>[...ids, envelopeId];
    final start = next.length > _deliveredEnvelopeIdsLimit
        ? next.length - _deliveredEnvelopeIdsLimit
        : 0;
    await box.put(_deliveredEnvelopeIdsStateKey, next.sublist(start));
  }

  Future<void> initialize() async {
    await _restoreIssuedGroupAdminDelegations();
    await _pendingOperationStore.restore();
    if (_messageRelayEnabled) {
      unawaited(_publishPrekeyBundle());
    }
    if (!_pendingOperationStore.isEmpty) {
      _pendingOperationRetryScheduler.schedule();
    }
  }

  Future<void> _restoreIssuedGroupAdminDelegations() async {
    final box = _stateBox;
    if (box == null) return;
    final raw = box.get(_issuedGroupAdminDelegationsStateKey);
    if (raw is! Map) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final entry in raw.entries) {
      final groupId = entry.key;
      final snapshot = entry.value;
      if (groupId is! String || snapshot is! Map) continue;
      final version = snapshot['version'];
      final rawTokens = snapshot['tokens'];
      if (version is! int || rawTokens is! List) continue;
      final tokens = rawTokens
          .whereType<Map>()
          .map((token) => Map<String, dynamic>.from(token))
          .where((token) {
            final expiresAtMs = token['expiresAtMs'];
            return expiresAtMs is int && expiresAtMs > nowMs;
          })
          .toList(growable: false);
      if (tokens.isEmpty) continue;
      _issuedGroupAdminDelegationsByGroupId[groupId] = (
        version: version,
        tokens: tokens,
      );
    }
    if (_issuedGroupAdminDelegationsByGroupId.isNotEmpty) {
      _log(
        'group-admin-delegations:restored '
        'groups=${_issuedGroupAdminDelegationsByGroupId.length}',
      );
    }
  }

  Future<void> _persistIssuedGroupAdminDelegations() async {
    final box = _stateBox;
    if (box == null) return;
    final payload = <String, dynamic>{
      for (final entry in _issuedGroupAdminDelegationsByGroupId.entries)
        entry.key: <String, dynamic>{
          'version': entry.value.version,
          'tokens': entry.value.tokens
              .map((token) => Map<String, dynamic>.from(token))
              .toList(growable: false),
        },
    };
    await box.put(_issuedGroupAdminDelegationsStateKey, payload);
  }

  /// Унифицированная отправка payload:
  /// - `direct` использует session-based reliable messaging;
  /// - `group` использует relay group envelope с fanout по `recipients`.
  Future<void> _keyControlDispatch = Future<void>.value();

  Future<void> Function(AcceptedGroupKeyControl)? _onAcceptedGroupKeyControl;

  void setAcceptedGroupKeyControlHandler(
    Future<void> Function(AcceptedGroupKeyControl) handler,
  ) => _onAcceptedGroupKeyControl = handler;

  Future<T> _serializeKeyControl<T>(Future<T> Function() send) {
    final result = _keyControlDispatch.then((_) => send());
    _keyControlDispatch = result.then<void>(
      (_) {},
      onError: (Object _) {
        // The initiating send or retry observes the failure.
      },
    );
    return result;
  }

  Future<ReliableSendReceipt> sendPayload(
    String targetId,
    Map<String, dynamic> payload, {
    MessagingTargetKind targetKind = MessagingTargetKind.direct,
    List<String>? recipients,
    String? messageId,
    bool forcePlain = false,
    bool persistIfNeeded = true,
  }) {
    Future<ReliableSendReceipt> send() => _sendPayload(
      targetId,
      payload,
      targetKind: targetKind,
      recipients: recipients,
      messageId: messageId,
      forcePlain: forcePlain,
      persistIfNeeded: persistIfNeeded,
    );
    return targetKind == MessagingTargetKind.direct &&
            isGroupKeyDeliveryControl(payload['kind'])
        ? _serializeKeyControl(send)
        : send();
  }

  Future<ReliableSendReceipt> _sendPayload(
    String targetId,
    Map<String, dynamic> payload, {
    MessagingTargetKind targetKind = MessagingTargetKind.direct,
    List<String>? recipients,
    String? messageId,
    bool forcePlain = false,
    bool persistIfNeeded = true,
  }) => AppFileLogger.context.trace(
    DiagnosticEventCode.chatSend,
    DiagnosticComponent.chat,
    DiagnosticStage.operation,
    () async {
      InboundExecution.current?.check();
      final operationId = ReliableOperationId.pendingMessage(
        isGroup: targetKind == MessagingTargetKind.group,
        targetId: targetId,
        messageId: messageId,
      );
      final keyControl =
          targetKind == MessagingTargetKind.direct &&
          isGroupKeyDeliveryControl(payload['kind']);
      void reportUndelivered() {
        if (keyControl) return;
        _sendStatusController.add(
          ReliableSendStatus(
            peerId: targetId,
            messageId: messageId ?? operationId,
            status: ReliableSendState.undelivered,
          ),
        );
      }

      if (keyControl &&
          persistIfNeeded &&
          _pendingOperationStore.contains(operationId)) {
        // The durable operation already owns the signature and retry backoff.
        return ReliableSendReceipt.empty;
      }
      if (keyControl &&
          groupTransportAdmission != null &&
          !await groupTransportAdmission!(targetId, payload, null)) {
        throw const _GroupPublicationRejected();
      }
      if (persistIfNeeded) {
        await AppFileLogger.context.trace(
          DiagnosticEventCode.pendingCommit,
          DiagnosticComponent.storage,
          DiagnosticStage.persist,
          () => _pendingOperationStore.upsert(
            ReliablePendingOperation.directOrGroupPayload(
              operationId: operationId,
              targetId: targetId,
              payload: payload,
              operationKind: targetKind == MessagingTargetKind.group
                  ? ReliablePendingOperationKind.groupPayload
                  : ReliablePendingOperationKind.directPayload,
              recipients: recipients,
              messageId: messageId,
              forcePlain: forcePlain,
            ),
          ),
        );
        _pendingOperationRetryScheduler.schedule();
      }

      try {
        if (targetKind == MessagingTargetKind.group) {
          final normalizedRecipients =
              (recipients ?? const <String>[])
                  .map((item) => item.trim())
                  .where((item) => item.isNotEmpty)
                  .toSet()
                  .toList(growable: false)
                ..sort();
          final attempt = await _sendGroupPayload(
            targetId,
            normalizedRecipients,
            payload,
            messageId: messageId,
          );
          if (attempt.result == _SendAttemptResult.sent) {
            await _pendingOperationStore.remove(operationId);
            return attempt.receipt;
          } else {
            reportUndelivered();
            _pendingOperationRetryScheduler.schedule();
            return ReliableSendReceipt.empty;
          }
        }
        final attempt = await _sendDirectPayload(
          targetId,
          payload,
          messageId: messageId,
          forcePlain: forcePlain,
          queuePendingOnMissingSession: persistIfNeeded,
          pendingOperationId: operationId,
        );
        if (attempt.result == _SendAttemptResult.sent) {
          await _pendingOperationStore.remove(operationId);
          if (keyControl) {
            await _notifyAcceptedGroupKeyControl(
              targetId,
              payload,
              attempt.receipt,
            );
          }
          return attempt.receipt;
        } else {
          reportUndelivered();
          _pendingOperationRetryScheduler.schedule();
          return ReliableSendReceipt.empty;
        }
      } on _GroupPublicationRejected {
        await _pendingOperationStore.remove(operationId);
        reportUndelivered();
        rethrow;
      } on RelayGroupMembershipRejected {
        await _pendingOperationStore.remove(operationId);
        reportUndelivered();
        rethrow;
      } on RelayUnavailableException catch (error) {
        AppFileLogger.context.event(
          DiagnosticEventCode.relayDispatch,
          DiagnosticComponent.relay,
          DiagnosticStage.dispatch,
          DiagnosticResult.deferred,
          reason: DiagnosticReason.relayUnavailable,
          retryable: true,
        );
        if (!keyControl) _log('send deferred target=$targetId reason=$error');
        reportUndelivered();
        _pendingOperationRetryScheduler.schedule();
        return ReliableSendReceipt.empty;
      } catch (_) {
        reportUndelivered();
        _pendingOperationRetryScheduler.schedule();
        rethrow;
      }
    },
    outcome: (receipt) =>
        receipt.sent ? DiagnosticResult.success : DiagnosticResult.deferred,
    reason: (receipt) =>
        receipt.sent ? DiagnosticReason.none : DiagnosticReason.retryRequired,
  );

  Future<void> _notifyAcceptedGroupKeyControl(
    String peerId,
    Map<String, dynamic> payload,
    ReliableSendReceipt receipt,
  ) async {
    final notify = _onAcceptedGroupKeyControl;
    final kind = payload['kind'];
    final body = payload['text'];
    if (notify == null || _disposed || kind is! String || body is! String) {
      return;
    }
    try {
      final scope = ReliableOperationId.keyControlScope(kind: kind, text: body);
      if (scope == null || !scope.wakesAfterQuorum || scope.version <= 0) {
        return;
      }
      await notify(
        AcceptedGroupKeyControl(
          recipient: peerId,
          groupId: scope.groupId,
          version: scope.version,
          relayServers: receipt.relayServers,
        ),
      );
    } on FormatException {
      AppFileLogger.context.event(
        DiagnosticEventCode.relayDispatch,
        DiagnosticComponent.relay,
        DiagnosticStage.validation,
        DiagnosticResult.failed,
        reason: DiagnosticReason.invalidEnvelope,
      );
    } catch (_) {
      // Relay acceptance is durable. The recipient can also fetch on its next
      // wake, reconnect or resume. The push trace records the classified error.
    }
  }

  Future<void> discardPendingPayload({
    required MessagingTargetKind targetKind,
    required String targetId,
    required String messageId,
  }) async {
    final normalizedMessageId = messageId.trim();
    if (normalizedMessageId.isEmpty) {
      return;
    }
    final operationId = ReliableOperationId.pendingMessage(
      isGroup: targetKind == MessagingTargetKind.group,
      targetId: targetId,
      messageId: normalizedMessageId,
    );
    await _pendingOperationStore.remove(operationId);
  }

  final Future<bool> Function(String, Map<String, dynamic>, List<String>?)?
  groupTransportAdmission;
  final bool? Function(String)? supportsLongRelayRetention;

  Future<_SendAttempt> _sendDirectPayload(
    String peerId,
    Map<String, dynamic> payload, {
    String? messageId,
    bool forcePlain = false,
    bool queuePendingOnMissingSession = true,
    required String pendingOperationId,
  }) async {
    final freeze = isGroupKeyDeliveryControl(payload['kind']);
    if (!freeze) {
      _log(
        'send target=peer:$peerId encryption=${_encryptionEnabled ? "on" : "off"} relayEnabled=$_messageRelayEnabled',
      );
    }

    if (!_messageRelayEnabled) {
      if (!freeze) {
        _log('send failed target=peer:$peerId reason=relay not configured');
      }
      AppFileLogger.context.event(
        DiagnosticEventCode.relayDispatch,
        DiagnosticComponent.relay,
        DiagnosticStage.dispatch,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.relayUnavailable,
        retryable: true,
        candidates: 0,
      );
      return _SendAttempt.deferred();
    }
    _relayCatchUp.resetBackoff();

    Future<bool> admit() async =>
        !freeze ||
        groupTransportAdmission == null ||
        await groupTransportAdmission!(peerId, payload, null);
    if (freeze && !await admit()) throw const _GroupPublicationRejected();
    final sealed = freeze
        ? _pendingOperationStore.sealedEnvelope(pendingOperationId)
        : null;
    if (sealed != null) {
      final receipt = await _submitDirectEnvelope(peerId, sealed);
      return receipt.sent
          ? _SendAttempt.sent(receipt)
          : _SendAttempt.deferred();
    }
    if (!_encryptionEnabled || forcePlain) {
      if (requiresSecureKeyControl(payload)) {
        throw StateError('Group key control requires an encrypted session');
      }
      final plainPayload = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
      final receipt = await _sendControlEnvelope(
        peerId: peerId,
        type: ReliableEnvelopeType.plainMessage,
        payload: plainPayload,
        id: messageId ?? DateTime.now().microsecondsSinceEpoch.toString(),
      );
      return _SendAttempt.sent(receipt);
    }

    if (!await _sessionController.ensureSessionForPeer(peerId)) {
      AppFileLogger.context.event(
        DiagnosticEventCode.messageEncrypt,
        DiagnosticComponent.chat,
        DiagnosticStage.encrypt,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.sessionKeyUnavailable,
        retryable: true,
      );
      if (queuePendingOnMissingSession && !requiresSecureKeyControl(payload)) {
        _pendingMessages
            .putIfAbsent(peerId, () => [])
            .add(Map<String, dynamic>.from(payload));
      }

      if (_sessionController.markHandshakeInFlight(peerId)) {
        try {
          await _sessionController.sendHandshakeInit(peerId);
        } catch (_) {
          _sessionController.clearHandshakeInFlight(peerId);
          rethrow;
        }
      }

      return _SendAttempt.deferred();
    }

    final plainPayload = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    final encrypted = await AppFileLogger.context.trace(
      DiagnosticEventCode.messageEncrypt,
      DiagnosticComponent.chat,
      DiagnosticStage.encrypt,
      () => _sessions.encrypt(peerId, plainPayload),
      classify: (_) => DiagnosticReason.encryptionFailed,
    );

    final receipt = await _sendControlEnvelope(
      peerId: peerId,
      type: ReliableEnvelopeType.secureMessage,
      admit: freeze ? admit : null,
      sealFor: freeze ? pendingOperationId : null,
      payload: encrypted,
      id: freeze
          ? _keyTransportId()
          : messageId ?? DateTime.now().microsecondsSinceEpoch.toString(),
      ttlSeconds: reliableEncryptedDirectTtlSeconds(payload),
    );
    return freeze && !receipt.sent
        ? _SendAttempt.deferred()
        : _SendAttempt.sent(receipt);
  }

  Future<_SendAttempt> _sendGroupPayload(
    String groupId,
    List<String> recipients,
    Map<String, dynamic> payload, {
    String? messageId,
  }) async {
    _log(
      'send target=group:$groupId encryption=group-key relayEnabled=$_messageRelayEnabled recipients=${recipients.length}',
    );
    if (!_messageRelayEnabled) {
      _log('send failed target=group:$groupId reason=relay not configured');
      AppFileLogger.context.event(
        DiagnosticEventCode.relayDispatch,
        DiagnosticComponent.relay,
        DiagnosticStage.dispatch,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.relayUnavailable,
        retryable: true,
        candidates: 0,
      );
      return _SendAttempt.deferred();
    }
    _relayCatchUp.resetBackoff();

    final envelopeId =
        messageId ?? DateTime.now().microsecondsSinceEpoch.toString();
    final timestampMs = DateTime.now().millisecondsSinceEpoch;
    final normalizedRecipients =
        recipients
            .map((item) => item.trim())
            .where((item) => item.isNotEmpty)
            .toSet()
            .toList(growable: false)
          ..sort();
    if (normalizedRecipients.isEmpty) {
      throw ArgumentError('recipients must not be empty');
    }

    final plainPayload = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    final envelope = {
      "id": envelopeId,
      "type": ReliableEnvelopeType.plainMessage.name,
      "ts": timestampMs,
      "payload": base64Encode(plainPayload),
    };
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(envelope)));
    final signaturePayload = buildReliableGroupSignaturePayload(
      envelopeId: envelopeId,
      from: _selfId,
      groupId: groupId,
      recipients: normalizedRecipients,
      timestampMs: timestampMs,
      ttlSeconds: 86400,
      payload: bytes,
    );
    final signature = await _sessions.signatures.sign(
      signaturePayload,
      _sessions.identity.signingKeyPair,
    );
    final signingPub = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );

    final relayEnvelope = RelayGroupEnvelope(
      id: envelopeId,
      from: _selfId,
      groupId: groupId,
      recipientIds: normalizedRecipients,
      timestampMs: timestampMs,
      ttlSeconds: 86400,
      payload: bytes,
      signature: signature,
      senderSigningPublicKey: signingPub,
    );
    if (groupTransportAdmission != null &&
        !await groupTransportAdmission!(
          groupId,
          payload,
          normalizedRecipients,
        )) {
      throw const _GroupPublicationRejected();
    }

    final receipt = await AppFileLogger.context.trace(
      DiagnosticEventCode.relayDispatch,
      DiagnosticComponent.relay,
      DiagnosticStage.dispatch,
      () => _relay.storeGroup(relayEnvelope),
      outcome: (receipt) => receipt.quorumSatisfied
          ? DiagnosticResult.success
          : DiagnosticResult.deferred,
      reason: (receipt) => receipt.quorumSatisfied
          ? DiagnosticReason.none
          : DiagnosticReason.quorumNotReached,
    );
    final sendReceipt = ReliableSendReceipt(
      sent: receipt.quorumSatisfied,
      relayServers: receipt.serverUrls,
      relayWriteReceipt: receipt,
    );
    _log(
      'group-store ok group=$groupId message=$envelopeId '
      'recipients=${normalizedRecipients.length} relayServers=${receipt.serverUrls.length}',
    );
    return sendReceipt.sent
        ? _SendAttempt.sent(sendReceipt)
        : _SendAttempt.deferred();
  }

  Future<void> updateGroupMembers({
    required String groupId,
    required String ownerPeerId,
    required List<String> memberPeerIds,
    int ttlSeconds = 86400,
    int? delegationVersion,
    List<String> adminPeerIds = const <String>[],
    String? memberAction,
    List<String> changedPeerIds = const <String>[],
    Map<String, dynamic>? adminDelegation,
    bool requireConfirmation = false,
  }) async {
    if (!_messageRelayEnabled) {
      _log('updateGroupMembers failed: message relay is not configured');
      throw RelayUnavailableException(
        details: 'no message relay server configured',
      );
    }
    final normalizedMembers =
        memberPeerIds
            .map((item) => item.trim())
            .where((item) => item.isNotEmpty)
            .toSet()
            .toList(growable: false)
          ..sort();
    if (normalizedMembers.isEmpty) {
      throw ArgumentError('memberPeerIds must not be empty');
    }

    final envelopeId =
        'members:$groupId:${DateTime.now().microsecondsSinceEpoch}';
    await _pendingOperationStore.upsert(
      ReliablePendingOperation.groupMembers(
        operationId: envelopeId,
        groupId: groupId,
        ownerPeerId: ownerPeerId,
        memberPeerIds: normalizedMembers,
        ttlSeconds: ttlSeconds,
        delegationVersion: delegationVersion,
        adminPeerIds: adminPeerIds,
        memberAction: memberAction,
        changedPeerIds: changedPeerIds,
        adminDelegation: adminDelegation,
      ),
    );
    _pendingOperationRetryScheduler.schedule();
    try {
      final receipt = await _sendGroupMembersUpdate(
        operationId: envelopeId,
        groupId: groupId,
        ownerPeerId: ownerPeerId,
        memberPeerIds: normalizedMembers,
        ttlSeconds: ttlSeconds,
        delegationVersion: delegationVersion,
        adminPeerIds: adminPeerIds,
        memberAction: memberAction,
        changedPeerIds: changedPeerIds,
        adminDelegation: adminDelegation,
      );
      if (receipt.quorumSatisfied) {
        await _pendingOperationStore.remove(envelopeId);
      } else {
        _log(
          'updateGroupMembers degraded groupId=$groupId '
          'success=${receipt.successfulRelayIds.length}/'
          '${receipt.attemptedRelayIds.length} '
          'required=${receipt.requiredSuccessCount}',
        );
        _pendingOperationRetryScheduler.schedule();
      }
    } on RelayUnavailableException catch (error) {
      if (requireConfirmation) {
        await _pendingOperationStore.remove(envelopeId);
        rethrow;
      }
      _log('updateGroupMembers deferred groupId=$groupId reason=$error');
      _pendingOperationRetryScheduler.schedule();
      return;
    } catch (error) {
      if (_isTerminalGroupMembersAuthorizationFailure(error)) {
        await _pendingOperationStore.remove(envelopeId);
        _log(
          'updateGroupMembers terminal groupId=$groupId reason=authorization-rejected',
        );
        // The operation cannot be retried, but its caller must still learn
        // that the authoritative relay rejected the membership change. In
        // particular, group management must roll its optimistic local state
        // back before it starts distributing keys or messages to the new set.
        rethrow;
      }
      rethrow;
    }
  }

  Future<RelayWriteReceipt> _sendGroupMembersUpdate({
    required String operationId,
    required String groupId,
    required String ownerPeerId,
    required List<String> memberPeerIds,
    required int ttlSeconds,
    int? delegationVersion,
    List<String> adminPeerIds = const <String>[],
    String? memberAction,
    List<String> changedPeerIds = const <String>[],
    Map<String, dynamic>? adminDelegation,
  }) async {
    final timestampMs = DateTime.now().millisecondsSinceEpoch;
    final signingPub = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );
    final delegations = <Map<String, dynamic>>[];
    if (delegationVersion != null) {
      final protectedPeerIds = <String>{ownerPeerId, ...adminPeerIds}.toList()
        ..sort();
      final issued = _issuedGroupAdminDelegationsByGroupId[groupId];
      final issuedAdminPeerIds = issued?.tokens
          .map((token) => token['adminPeerId'])
          .whereType<String>()
          .toSet();
      if (issued != null &&
          issuedAdminPeerIds != null &&
          issued.version == delegationVersion &&
          issuedAdminPeerIds.length == adminPeerIds.toSet().length &&
          issuedAdminPeerIds.containsAll(adminPeerIds)) {
        delegations.addAll(
          issued.tokens.map((token) => Map<String, dynamic>.from(token)),
        );
      } else {
        for (final adminPeerId in adminPeerIds) {
          final expiresAtMs =
              timestampMs + _groupAdminDelegationTtl.inMilliseconds;
          final tokenSignature = await _sessions.signatures.sign(
            buildReliableGroupAdminDelegationPayload(
              groupId: groupId,
              adminPeerId: adminPeerId,
              permissions: const <String>['members:add', 'members:remove'],
              expiresAtMs: expiresAtMs,
              delegationVersion: delegationVersion,
              protectedPeerIds: protectedPeerIds,
            ),
            _sessions.identity.signingKeyPair,
          );
          delegations.add(<String, dynamic>{
            'version': 1,
            'groupId': groupId,
            'adminPeerId': adminPeerId,
            'permissions': const <String>['members:add', 'members:remove'],
            'expiresAtMs': expiresAtMs,
            'delegationVersion': delegationVersion,
            'protectedPeerIds': protectedPeerIds,
            'ownerSigningPub': base64Encode(signingPub),
            'ownerSig': base64Encode(tokenSignature),
          });
        }
      }
    }
    final normalizedChanged =
        changedPeerIds
            .map((id) => id.trim())
            .where((id) => id.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    final signaturePayload = adminDelegation != null
        ? buildReliableDelegatedGroupMembersSignaturePayload(
            id: operationId,
            from: _selfId,
            groupId: groupId,
            ownerPeerId: ownerPeerId,
            memberPeerIds: memberPeerIds,
            timestampMs: timestampMs,
            ttlSeconds: ttlSeconds,
            memberAction: memberAction ?? '',
            changedPeerIds: normalizedChanged,
            delegationVersion: adminDelegation['delegationVersion'] as int,
            delegationExpiresAtMs: adminDelegation['expiresAtMs'] as int,
            delegationSignature: adminDelegation['ownerSig'] as String,
          )
        : delegationVersion == null
        ? buildReliableGroupMembersSignaturePayload(
            id: operationId,
            from: _selfId,
            groupId: groupId,
            ownerPeerId: ownerPeerId,
            memberPeerIds: memberPeerIds,
            timestampMs: timestampMs,
            ttlSeconds: ttlSeconds,
          )
        : buildReliableOwnerGroupMembersV3SignaturePayload(
            id: operationId,
            from: _selfId,
            groupId: groupId,
            ownerPeerId: ownerPeerId,
            memberPeerIds: memberPeerIds,
            timestampMs: timestampMs,
            ttlSeconds: ttlSeconds,
            delegationVersion: delegationVersion,
          );
    final signature = await _sessions.signatures.sign(
      signaturePayload,
      _sessions.identity.signingKeyPair,
    );
    final envelope = RelayGroupMembersUpdateEnvelope(
      id: operationId,
      from: _selfId,
      groupId: groupId,
      ownerPeerId: ownerPeerId,
      memberPeerIds: memberPeerIds,
      timestampMs: timestampMs,
      ttlSeconds: ttlSeconds,
      signature: signature,
      senderSigningPublicKey: signingPub,
      delegationVersion: delegationVersion,
      adminDelegations: delegations,
      memberAction: memberAction,
      changedPeerIds: normalizedChanged,
      adminDelegation: adminDelegation,
    );
    return _relay.updateGroupMembers(envelope);
  }

  Future<String> storeBlob({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async => (await storeBlobWithReceipt(
    scopeKind: scopeKind,
    targetId: targetId,
    fileName: fileName,
    mimeType: mimeType,
    bytes: bytes,
    blobId: blobId,
    onProgress: onProgress,
  )).blobId;

  Future<RelayBlobStoreReceipt> storeBlobWithReceipt({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async {
    if (!_messageRelayEnabled) {
      _log(
        'blob store failed scope=$scopeKind target=$targetId reason=relay not configured',
      );
      throw RelayUnavailableException(
        details: 'no message relay server configured',
      );
    }

    final scopeId = switch (scopeKind) {
      RelayBlobScopeKind.group => targetId,
      RelayBlobScopeKind.direct => buildDirectBlobScopeId(_selfId, targetId),
    };
    final envelopeId =
        blobId ?? DateTime.now().microsecondsSinceEpoch.toString();
    final timestampMs = DateTime.now().millisecondsSinceEpoch;
    final signaturePayload = buildReliableBlobSignaturePayload(
      id: envelopeId,
      from: _selfId,
      groupId: scopeId,
      fileName: fileName,
      mimeType: mimeType,
      timestampMs: timestampMs,
      ttlSeconds: 86400,
      payload: bytes,
    );
    final signature = await _sessions.signatures.sign(
      signaturePayload,
      _sessions.identity.signingKeyPair,
    );
    final signingPub = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );

    final envelope = RelayBlobUploadEnvelope(
      id: envelopeId,
      from: _selfId,
      groupId: scopeId,
      fileName: fileName,
      mimeType: mimeType,
      timestampMs: timestampMs,
      ttlSeconds: 86400,
      payload: bytes,
      signature: signature,
      senderSigningPublicKey: signingPub,
    );
    return _relay.storeBlobWithReceipt(envelope, onProgress: onProgress);
  }

  Future<RelayBlobDownload> fetchBlob(
    String blobId, {
    List<String>? relayServers,
    void Function({
      required int receivedBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) {
    if (!_messageRelayEnabled) {
      _log('blob fetch failed blobId=$blobId reason=relay not configured');
      throw RelayUnavailableException(
        details: 'no message relay server configured',
      );
    }
    return _relay.fetchBlob(
      blobId,
      relayServers: relayServers,
      onProgress: onProgress,
    );
  }

  Future<void> _publishPrekeyBundle() {
    final current = _prekeyPublishInFlight;
    if (current != null) {
      return current;
    }
    final future = _doPublishPrekeyBundle();
    _prekeyPublishInFlight = future;
    future.whenComplete(() {
      if (identical(_prekeyPublishInFlight, future)) {
        _prekeyPublishInFlight = null;
      }
    });
    return future;
  }

  Future<void> _doPublishPrekeyBundle() async {
    if (_disposed || !_messageRelayEnabled) {
      return;
    }
    final timestampMs = DateTime.now().millisecondsSinceEpoch;
    final signingPublicKey = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );
    final agreementPublicKey = Uint8List.fromList(
      _sessions.identity.agreementPublicKey.bytes,
    );
    final prekeySignaturePayload = buildReliablePrekeyBundleSignaturePayload(
      peerId: _selfId,
      timestampMs: timestampMs,
      signingPublicKey: signingPublicKey,
      agreementPublicKey: agreementPublicKey,
    );
    final prekeySignature = await _sessions.signatures.sign(
      prekeySignaturePayload,
      _sessions.identity.signingKeyPair,
    );
    final bundle = <String, dynamic>{
      'peerId': _selfId,
      'timestampMs': timestampMs,
      'signingPublicKey': base64Encode(signingPublicKey),
      'agreementPublicKey': base64Encode(agreementPublicKey),
      'signature': base64Encode(prekeySignature),
    };
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(bundle)));
    final blobId = _prekeyBundleId(_selfId);
    final scopeId = 'prekey:$_selfId';
    final ttlSeconds = _prekeyPublishTtl.inSeconds;
    final signaturePayload = buildReliableBlobSignaturePayload(
      id: blobId,
      from: _selfId,
      groupId: scopeId,
      fileName: 'prekey.json',
      mimeType: 'application/vnd.peerlink.prekey+json',
      timestampMs: timestampMs,
      ttlSeconds: ttlSeconds,
      payload: bytes,
    );
    final blobSignature = await _sessions.signatures.sign(
      signaturePayload,
      _sessions.identity.signingKeyPair,
    );
    final envelope = RelayBlobUploadEnvelope(
      id: blobId,
      from: _selfId,
      groupId: scopeId,
      fileName: 'prekey.json',
      mimeType: 'application/vnd.peerlink.prekey+json',
      timestampMs: timestampMs,
      ttlSeconds: ttlSeconds,
      payload: bytes,
      signature: blobSignature,
      senderSigningPublicKey: signingPublicKey,
    );
    try {
      await _relay.storeBlob(envelope);
      _log('prekey:publish ok peer=$_selfId ttlSeconds=$ttlSeconds');
    } catch (error) {
      _log('prekey:publish failed peer=$_selfId error=$error');
    }
  }

  String _prekeyBundleId(String peerId) => 'prekey:$peerId';

  /// Отправляет direct control/data envelope (handshake/plain/secure) через relay.
  static String _keyTransportId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  Future<ReliableSendReceipt> _sendControlEnvelope({
    required String peerId,
    required ReliableEnvelopeType type,
    required Uint8List payload,
    String? id,
    int ttlSeconds = reliableDefaultTtlSeconds,
    Future<bool> Function()? admit,
    String? sealFor,
  }) async {
    final envelopeId = id ?? DateTime.now().microsecondsSinceEpoch.toString();
    final timestampMs = DateTime.now().millisecondsSinceEpoch;
    if (sealFor == null) {
      _log('send:envelope type=${type.name} to=$peerId id=$envelopeId');
    }
    final envelope = {
      "id": envelopeId,
      "type": type.name,
      "ts": timestampMs,
      "payload": base64Encode(payload),
      "senderIdentityBundleV3": _sessions.identity.identityBundleV3Json,
    };

    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(envelope)));
    final signaturePayload = buildReliableSignaturePayload(
      envelopeId: envelopeId,
      from: _selfId,
      to: peerId,
      timestampMs: timestampMs,
      ttlSeconds: ttlSeconds,
      payload: bytes,
    );
    final signature = await _sessions.signatures.sign(
      signaturePayload,
      _sessions.identity.signingKeyPair,
    );
    final signingPub = Uint8List.fromList(
      _sessions.identity.signingPublicKey.bytes,
    );
    final relayEnvelope = RelayEnvelope(
      id: envelopeId,
      from: _selfId,
      to: peerId,
      timestampMs: timestampMs,
      ttlSeconds: ttlSeconds,
      payload: bytes,
      signature: signature,
      senderSigningPublicKey: signingPub,
    );

    final committed = sealFor == null
        ? relayEnvelope
        : await _pendingOperationStore.seal(sealFor, relayEnvelope);
    if (admit != null && !await admit()) {
      throw const _GroupPublicationRejected();
    }
    return _submitDirectEnvelope(peerId, committed);
  }

  Future<ReliableSendReceipt> _submitDirectEnvelope(
    String peerId,
    RelayEnvelope relayEnvelope,
  ) async {
    InboundExecution.current?.check(network: true);
    if (relayEnvelope.to != peerId ||
        relayEnvelope.from != _selfId ||
        relayEnvelope.timestampMs + relayEnvelope.ttlSeconds * 1000 <=
            DateTime.now().millisecondsSinceEpoch) {
      throw StateError('Signed envelope is unavailable');
    }
    final receipt = await AppFileLogger.context.trace(
      DiagnosticEventCode.relayDispatch,
      DiagnosticComponent.relay,
      DiagnosticStage.dispatch,
      () => _relay.store(
        relayEnvelope,
        preferredServers:
            _peerRelayDirectory?.freshRelayServersFor(peerId) ??
            const <String>[],
      ),
      outcome: (receipt) => receipt.quorumSatisfied
          ? DiagnosticResult.success
          : DiagnosticResult.deferred,
      reason: (receipt) => receipt.quorumSatisfied
          ? DiagnosticReason.none
          : DiagnosticReason.quorumNotReached,
    );
    final sendReceipt = ReliableSendReceipt(
      sent: receipt.quorumSatisfied,
      relayServers: receipt.serverUrls,
      relayWriteReceipt: receipt,
    );
    if (receipt.quorumSatisfied) {
      if (relayEnvelope.ttlSeconds == reliableGroupKeyTtlSeconds) {
        final verified = receipt.serverUrls
            .where(
              (endpoint) => supportsLongRelayRetention?.call(endpoint) == true,
            )
            .length;
        final allVerified =
            verified > 0 && verified == receipt.serverUrls.length;
        AppFileLogger.context.event(
          DiagnosticEventCode.relayDispatch,
          DiagnosticComponent.relay,
          DiagnosticStage.validation,
          allVerified ? DiagnosticResult.success : DiagnosticResult.deferred,
          reason: allVerified
              ? DiagnosticReason.none
              : DiagnosticReason.relayKeyRetentionUnverified,
          checkpoint: DiagnosticCheckpoint.groupKeyRelayRetention,
          count: verified,
        );
      }
      if (relayEnvelope.ttlSeconds != reliableGroupKeyTtlSeconds) {
        _sendStatusController.add(
          ReliableSendStatus(
            peerId: peerId,
            messageId: relayEnvelope.id,
            status: ReliableSendState.sent,
          ),
        );
      }
    }
    return sendReceipt;
  }

  Future<int> pollRelay({List<String>? relayServers}) async {
    return _relayCatchUp.poll(relayServers: relayServers);
  }

  void setRunnerForeground(bool foreground) {
    _relayCatchUp.setForegroundAllowed(foreground);
    _pendingOperationRetryScheduler.setAutomatic(
      foreground && _allowAutomaticWork,
    );
  }

  Future<int> pollRelayForWake({
    List<String>? relayServers,
    required DateTime deadline,
  }) async {
    final fetched = await _relayCatchUp.pollForWake(
      relayServers: relayServers,
      deadline: deadline,
    );
    await _pendingOperationRetryScheduler.retryDueOperations(
      canContinue: () =>
          !_disposed &&
          (InboundExecution.current?.canContinue ??
              DateTime.now().isBefore(deadline)),
      keyControlsOnly: true,
    );
    return fetched;
  }

  /// Bind once in composition to existing durable Chat owners. Unlike stream
  /// listeners, the handler must await canonical persistence and deferred refs.
  /// It must use bounded network ports and never render platform notifications.
  BoundedInboundPipeline createBoundedInbound({
    Future<void> Function(InboundExecution)? drainMedia,
    String? priorityEnvelopeId,
    required Future<InboundNotification?> Function(
      ReliableMessageEnvelope envelope,
      InboundExecution execution,
    )
    persist,
    required InboundNotificationSink notify,
  }) => _relayCatchUp.createBoundedPipeline(
    drainMedia: drainMedia,
    priorityEnvelopeId: priorityEnvelopeId,
    isConfigurationValid: () => _deliveryLedger is ReliableAtomicDeliveryLedger,
    notify: notify,
    handle:
        ({
          required envelopeId,
          required fromPeerId,
          groupId,
          required timestampMs,
          required bytes,
          required execution,
        }) async {
          InboundNotification? projection;
          var firstDelivery = false;
          final durable = await _inboundProcessor.handleReliableEnvelope(
            envelopeId: envelopeId,
            fromPeerId: fromPeerId,
            groupId: groupId,
            timestampMs: timestampMs,
            bytes: bytes,
            execution: execution,
            onNewDurableDelivery: () {
              firstDelivery = true;
            },
            delivery: (envelope) async {
              execution.check();
              try {
                projection = await persist(envelope, execution);
              } on InboundStopped {
                rethrow;
              } on ReliableDeliveryDeferredException catch (failure) {
                // A crypto/media deferral is not a persistence failure. Keep
                // the encrypted envelope at Relay, without ACK/ledger commit.
                throw InboundStopped(
                  InboundRunStatus.retryRequired,
                  reason: failure.diagnosticReason,
                );
              } catch (_) {
                throw const InboundStopped(InboundRunStatus.storageUnavailable);
              }
              return true;
            },
          );
          return InboundDeliveryOutcome(
            durable: durable,
            notification: firstDelivery ? projection : null,
          );
        },
  );

  Future<bool> _handleReliableEnvelope({
    required String envelopeId,
    required String fromPeerId,
    String? groupId,
    required int timestampMs,
    required Uint8List bytes,
  }) async {
    return _inboundProcessor.handleReliableEnvelope(
      envelopeId: envelopeId,
      fromPeerId: fromPeerId,
      groupId: groupId,
      timestampMs: timestampMs,
      bytes: bytes,
    );
  }

  Future<void> _flushPendingSecureInbound(String peerId) async {
    await _inboundProcessor.flushPendingSecureInbound(peerId);
  }

  Future<bool> _deliverIncomingEnvelope(
    ReliableMessageEnvelope envelope,
  ) async {
    _incomingController.add(envelope);
    final handler = _incomingHandler;
    if (handler == null) {
      // A broadcast stream cannot attest that a consumer committed storage.
      // Keep relay replay possible during composition/teardown gaps.
      AppFileLogger.context.event(
        DiagnosticEventCode.chatInboundDispatch,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.inboundHandlerUnavailable,
        checkpoint: DiagnosticCheckpoint.foregroundDelivery,
      );
      return false;
    }

    try {
      return await handler(envelope);
    } catch (error, stack) {
      if (error is ReliableDeliveryDeferredException &&
          error.acknowledgeImmediately) {
        _log(
          'recv:delivery terminal drop id=${envelope.id} '
          'peer=${envelope.fromPeerId} reason=${error.reason}',
        );
        return true;
      }
      AppFileLogger.context.event(
        DiagnosticEventCode.chatInboundDispatch,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        error is ReliableDeliveryDeferredException
            ? DiagnosticResult.deferred
            : DiagnosticResult.failed,
        reason: classifyDiagnosticError(error),
        failureKind: diagnosticFailureKind(error),
        checkpoint: DiagnosticCheckpoint.foregroundDelivery,
      );
      _log(
        'recv:delivery handler failed id=${envelope.id} '
        'peer=${envelope.fromPeerId} error=$error stack=$stack',
      );
      return false;
    }
  }

  /// Отправляет накопленные сообщения после успешного установления сессии.
  Future<void> _flushPending(String peerId) async {
    if (!await _sessionController.ensureSessionForPeer(peerId)) {
      return;
    }

    final queue = _pendingMessages.remove(peerId);
    if (queue == null || queue.isEmpty) {
      return;
    }

    for (final pendingPayload in queue) {
      await sendPayload(peerId, pendingPayload);
    }
  }

  Future<bool> _retryPendingOperation(
    ReliablePendingOperation operation,
  ) async {
    if (operation.isKeyDelivery) {
      return _serializeKeyControl(() {
        if (!_pendingOperationStore.isCurrent(operation)) {
          return Future.value(true);
        }
        return _retryPendingPayload(operation);
      });
    }
    switch (operation.kind) {
      case ReliablePendingOperationKind.directPayload:
      case ReliablePendingOperationKind.groupPayload:
        return _retryPendingPayload(operation);
      case ReliablePendingOperationKind.groupMembers:
        try {
          final receipt = await _sendGroupMembersUpdate(
            operationId: operation.operationId,
            groupId: operation.groupId!,
            ownerPeerId: operation.ownerPeerId!,
            memberPeerIds: operation.memberPeerIds!,
            ttlSeconds: operation.ttlSeconds ?? 86400,
            delegationVersion: operation.delegationVersion,
            adminPeerIds: operation.adminPeerIds ?? const <String>[],
            memberAction: operation.memberAction,
            changedPeerIds: operation.changedPeerIds ?? const <String>[],
            adminDelegation: operation.adminDelegation,
          );
          if (!receipt.quorumSatisfied) {
            _log(
              'pending:retry degraded ${operation.diagnosticsSummary()} '
              'success=${receipt.successfulRelayIds.length}/'
              '${receipt.attemptedRelayIds.length} '
              'required=${receipt.requiredSuccessCount}',
            );
          }
          return receipt.quorumSatisfied;
        } catch (error) {
          if (_isTerminalGroupMembersAuthorizationFailure(error)) {
            _log(
              'pending:retry terminal ${operation.diagnosticsSummary()} '
              'reason=authorization-rejected',
            );
            return true;
          }
          rethrow;
        }
    }
  }

  Future<bool> _retryPendingPayload(ReliablePendingOperation operation) async {
    try {
      await _sendPayload(
        operation.targetId!,
        operation.payload!,
        targetKind: operation.kind == ReliablePendingOperationKind.groupPayload
            ? MessagingTargetKind.group
            : MessagingTargetKind.direct,
        recipients: operation.recipients,
        messageId: operation.messageId,
        forcePlain: operation.forcePlain,
        persistIfNeeded: false,
      );
    } on _GroupPublicationRejected {
      return true;
    } on RelayGroupMembershipRejected {
      rethrow;
    } catch (_) {
      return false;
    }
    return operation.isKeyDelivery
        ? !_pendingOperationStore.isCurrent(operation)
        : !_pendingOperationStore.contains(operation.operationId);
  }

  bool _isTerminalGroupMembersAuthorizationFailure(Object error) {
    if (error is RelayAdminDelegationRejected) return true;
    final message = error.toString();
    return message.contains('group-members-update') &&
        (message.contains('owner mismatch') ||
            message.contains('delegation') ||
            message.contains('membership delta mismatch'));
  }

  void _handlePendingOperationGiveUp(ReliablePendingOperation operation) {
    if (operation.isKeyDelivery) return;
    switch (operation.kind) {
      case ReliablePendingOperationKind.directPayload:
      case ReliablePendingOperationKind.groupPayload:
        final targetId = operation.targetId;
        final messageId = operation.messageId;
        if (targetId == null || messageId == null) {
          return;
        }
        if (operation.kind == ReliablePendingOperationKind.directPayload) {
          _pendingMessages.remove(targetId);
          _sessionController.stopHandshakeRetry(
            targetId,
            reason: 'pending-giveup',
          );
        }
        _sendStatusController.add(
          ReliableSendStatus(
            peerId: targetId,
            messageId: messageId,
            status: ReliableSendState.undelivered,
          ),
        );
      case ReliablePendingOperationKind.groupMembers:
        return;
    }
  }

  /// Освобождает ресурсы и подписки надежного messaging-слоя.
  Future<void> dispose() async {
    _disposed = true;
    _relayCatchUp.stop();
    await _pendingOperationRetryScheduler.stopAndWait();
    await _relayCatchUp.waitForIdle();
    await _sessionController.dispose();
    await _incomingController.close();
    await _errorController.close();
    await _sendStatusController.close();
    _pendingOperationRetryScheduler.cancel();
    _relayCatchUp.stop();
  }

  void _log(String message) {
    final shouldForceFileLog =
        message.startsWith('pending:') ||
        message.startsWith('prekey:') ||
        message.startsWith('group-store') ||
        message.startsWith('send deferred') ||
        message.startsWith('send failed') ||
        message.startsWith('updateGroupMembers deferred') ||
        message.startsWith('updateGroupMembers failed');
    AppFileLogger.log(
      '[reliable][$_selfId][${_logSeq++}] $message',
      name: 'reliable',
      level: shouldForceFileLog ? 900 : 0,
    );
  }
}

enum ReliableSendState { sent, undelivered }

class ReliableSendStatus {
  final String peerId;
  final String messageId;
  final ReliableSendState status;

  ReliableSendStatus({
    required this.peerId,
    required this.messageId,
    required this.status,
  });
}
