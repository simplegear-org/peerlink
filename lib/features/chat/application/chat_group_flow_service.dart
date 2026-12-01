// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';

import 'package:peerlink/core/security/group_key_delivery.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/group_admin_delegation_validator.dart';

/// A member must receive the owner's key; it must never mint a replacement.
class GroupKeyUnavailableException implements Exception, DiagnosticFailure {
  const GroupKeyUnavailableException(this.groupId);

  final String groupId;
  @override
  DiagnosticReason get diagnosticReason => DiagnosticReason.groupKeyUnavailable;
}

class GroupKeyRepairException implements Exception, DiagnosticFailure {
  const GroupKeyRepairException(this.diagnosticReason);
  @override
  final DiagnosticReason diagnosticReason;
}

class _GroupKeyRepairWindow {
  _GroupKeyRepairWindow(this.expiresAt);
  DateTime expiresAt;
  DateTime? lastRotationAt;
  int? distributedVersion;
  String? distributedMembership;
  bool inFlight = false;
}

class _GroupKeyRecoveryWindow {
  _GroupKeyRecoveryWindow(
    this.keyVersion,
    this.responders,
    this.expiresAt,
    this.context,
  );
  int keyVersion;
  final List<String> responders;
  DateTime expiresAt;
  final DiagnosticContext context;
  DateTime? nextAttemptAt;
  int attempts = 0;
  bool inFlight = false;
  DiagnosticReason? lastDeferred;
  final exact =
      <int, ({String messageId, String? sender, DateTime expiresAt})>{};
  final _attempted = <int>{};

  int? get nextVersion =>
      exact.keys
          .where((version) => !_attempted.contains(version))
          .firstOrNull ??
      exact.keys.firstOrNull;

  void forget(int version) {
    exact.remove(version);
    _attempted.remove(version);
  }

  void expireDemands(DateTime now) {
    final expired = exact.entries.where(
      (entry) => !now.isBefore(entry.value.expiresAt),
    );
    for (final entry in expired.toList()) {
      forget(entry.key);
    }
  }
}

class _ControlWakeWindow {
  _ControlWakeWindow(this.nextAt);
  final DateTime nextAt;
  bool inFlight = true;
  DiagnosticReason? lastDeferred;
}

class ChatGroupFlowService {
  static const _recoveryWindow = Duration(minutes: 15);
  static const _recoveryCooldown = Duration(seconds: 30);
  static const _maxRecoveryAttempts = 3;
  static const _maxRecoveryGroups = 256;
  static const _maxExactVersionsPerGroup = 32;
  static const _maxRecoveryVersionAdvance = 1024;
  final Map<String, _GroupKeyRecoveryWindow> _keyRecovery = {};
  final Map<String, _GroupKeyRepairWindow> _repairWindows = {};
  final Map<(String, String, DiagnosticCheckpoint, int), _ControlWakeWindow>
  _controlWakes = {};
  DateTime? _lastWakeCapacityReport;
  final DateTime Function() _now;
  final void Function()? onDeliveryPending;
  final void Function()? onAcknowledgementsPending;
  final DiagnosticContext? _diagnostic;
  DateTime? _lastRecoveryCapacityReport;
  static const Duration _delegationRecoveryPollInterval = Duration(
    milliseconds: 200,
  );
  final Duration delegationRequestCooldown;
  final Duration delegationRecoveryTimeout;
  final Map<String, DateTime> _lastDelegationRequestAt = <String, DateTime>{};

  final GroupFlowRuntimePort facade;
  final GroupKeyService groupKeyService;
  final ChatOutboundCodec outboundCodec;
  final String Function() nextLocalMessageId;
  final Future<Chat?> Function(String groupId)? readCurrentAuthority;

  ChatGroupFlowService({
    this.onDeliveryPending,
    this.onAcknowledgementsPending,
    required this.facade,
    required this.groupKeyService,
    required this.outboundCodec,
    required this.nextLocalMessageId,
    this.readCurrentAuthority,
    this.delegationRequestCooldown = const Duration(seconds: 10),
    this.delegationRecoveryTimeout = const Duration(seconds: 8),
    DateTime Function()? now,
    DiagnosticContext? diagnostic,
  }) : _now = now ?? DateTime.now,
       _diagnostic = diagnostic;

  Future<String> ensureGroupKey(Chat groupChat) async {
    final ledger = groupKeyService.deliveryStore;
    if (ledger != null) {
      final pair = await groupKeyService.loadCurrentKeyPair(groupChat.peerId);
      if (pair == null ||
          !groupChat.memberPeerIds.contains(facade.peerId) ||
          !await ledger.admits(
            groupChat.peerId,
            pair.version,
            groupChat.memberPeerIds.toSet(),
          )) {
        throw const GroupKeyRepairException(
          DiagnosticReason.groupKeyRepairMembershipChanged,
        );
      }
      return pair.keyBase64;
    }
    if (!groupChat.isOwner(facade.peerId)) {
      final key = await groupKeyService.loadCurrentKey(groupChat.peerId);
      if (key == null) throw GroupKeyUnavailableException(groupChat.peerId);
      return key;
    }
    return groupKeyService.ensureGroupKey(groupChat.peerId);
  }

  List<String> collectGroupRecipients(Chat groupChat) {
    final recipients = <String>{};
    for (final item in groupChat.memberPeerIds) {
      final peerId = item.trim();
      if (peerId.isNotEmpty && peerId != facade.peerId) {
        recipients.add(peerId);
      }
    }
    final list = recipients.toList(growable: false);
    list.sort();
    return list;
  }

  /// Returns only authorities that may resend an already distributed group key.
  /// A key-recovery request is sent to all of them so a temporarily offline
  /// owner does not prevent an authorized administrator from helping.
  List<String> collectGroupKeyRecoveryResponders(Chat groupChat) {
    final members = groupChat.memberPeerIds
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet();
    final candidates = <String>{
      (groupChat.ownerPeerId ?? '').trim(),
      ...groupChat.adminPeerIds.map((item) => item.trim()),
    };
    final responders = candidates
        .where(
          (peerId) =>
              peerId.isNotEmpty &&
              peerId != facade.peerId &&
              members.contains(peerId),
        )
        .toList(growable: false);
    responders.sort();
    return responders;
  }

  Future<bool> requestCurrentGroupKey(
    Chat groupChat, {
    required String failedMessageId,
    String? failedSenderPeerId,
    int? requestedKeyVersion,
    Chat? Function()? resolveChat,
  }) async {
    if (requestedKeyVersion != null &&
        (requestedKeyVersion <= 0 ||
            requestedKeyVersion > GroupKeyService.maxSafeKeyVersion)) {
      return false;
    }
    if (!groupChat.memberPeerIds.contains(facade.peerId)) return false;
    final ownerPeerId = (groupChat.ownerPeerId ?? '').trim();
    if (ownerPeerId.isEmpty) {
      return false;
    }
    final responders = collectGroupKeyRecoveryResponders(groupChat);
    String? activeSender(String? candidate) =>
        groupChat.memberPeerIds.contains(candidate) &&
            candidate != facade.peerId
        ? candidate
        : null;
    if (responders.isEmpty &&
        !(requestedKeyVersion == null &&
            activeSender(failedSenderPeerId) != null &&
            groupChat.isOwner(facade.peerId))) {
      return false;
    }
    final now = _now();
    _keyRecovery.removeWhere((_, state) {
      state.expireDemands(now);
      return state.exact.isEmpty &&
          !state.inFlight &&
          !now.isBefore(state.expiresAt);
    });
    var state = _keyRecovery[groupChat.peerId];
    final keyVersion = groupKeyService.keyVersionForGroup(groupChat.peerId);
    if (state != null &&
        !state.inFlight &&
        requestedKeyVersion == null &&
        state.exact.isEmpty &&
        (state.keyVersion != keyVersion ||
            state.responders.length != responders.length ||
            List.generate(
              responders.length,
              (i) => state!.responders[i] == responders[i],
            ).contains(false))) {
      _keyRecovery.remove(groupChat.peerId);
      state = null;
    }
    if (state == null) {
      if (_keyRecovery.length >= _maxRecoveryGroups) {
        if (_lastRecoveryCapacityReport == null ||
            now.difference(_lastRecoveryCapacityReport!) >= _recoveryCooldown) {
          _lastRecoveryCapacityReport = now;
          (_diagnostic ?? AppFileLogger.context).event(
            DiagnosticEventCode.groupKeyRecovery,
            DiagnosticComponent.chat,
            DiagnosticStage.recovery,
            DiagnosticResult.deferred,
            reason: DiagnosticReason.boundedStateLimitExceeded,
            checkpoint: DiagnosticCheckpoint.groupKeyRequest,
          );
        }
        return false;
      }
      state = _GroupKeyRecoveryWindow(
        keyVersion,
        responders,
        now.add(_recoveryWindow),
        _diagnostic ?? AppFileLogger.context,
      );
      _keyRecovery[groupChat.peerId] = state;
    }
    if (requestedKeyVersion != null &&
        !state.exact.containsKey(requestedKeyVersion)) {
      if (state.exact.length == _maxExactVersionsPerGroup) {
        _deferRecovery(state, DiagnosticReason.boundedStateLimitExceeded);
        return false;
      }
      state.exact[requestedKeyVersion] = (
        messageId: failedMessageId,
        sender: failedSenderPeerId,
        expiresAt: now.add(const Duration(days: 1)),
      );
      onDeliveryPending?.call();
    }
    if (state.inFlight) {
      _deferRecovery(state, DiagnosticReason.groupRecoveryInFlight);
      return false;
    }
    if (!now.isBefore(state.expiresAt)) {
      state.expiresAt = now.add(_recoveryWindow);
      state.attempts = 0;
      state.nextAttemptAt = null;
    }
    if (state.attempts >= _maxRecoveryAttempts) {
      _deferRecovery(state, DiagnosticReason.groupRecoveryBudgetExhausted);
      return false;
    }
    if (state.nextAttemptAt != null && now.isBefore(state.nextAttemptAt!)) {
      _deferRecovery(state, DiagnosticReason.groupRecoveryCooldown);
      return false;
    }
    // Move the selected version to the end so repeated failures of the same
    // envelope cannot take every slot in the shared group budget.
    final version = state.nextVersion;
    final demand = state.exact.remove(version);
    if (version != null && demand != null) {
      state._attempted.add(version);
      state.exact[version] = demand;
    }
    final sender = activeSender(demand?.sender ?? failedSenderPeerId);
    final syncSender =
        version == null && sender != null && groupChat.isOwner(facade.peerId);
    state.inFlight = true;
    state.attempts++;
    state.lastDeferred = null;
    state.nextAttemptAt = now.add(
      _recoveryCooldown * (1 << (state.attempts - 1)),
    );
    final active = state;
    try {
      return await active.context.trace<bool>(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        () async {
          // Only a fresh request reads durable state; repeated decrypt failures
          // remain coalesced without adding a database read to every attempt.
          final current = await active.context.trace(
            DiagnosticEventCode.groupKeyRecovery,
            DiagnosticComponent.chat,
            DiagnosticStage.read,
            () => groupKeyService.loadCurrentKeyPair(groupChat.peerId),
            checkpoint: DiagnosticCheckpoint.groupKeyRequest,
          );
          final reportedVersion = current?.version ?? 0;
          if (version != null &&
              await groupKeyService.loadKey(groupChat.peerId, version) !=
                  null) {
            active.forget(version);
            return false;
          }
          active.keyVersion = reportedVersion;
          Object? enqueueError;
          if (syncSender) {
            try {
              final synced = await resendCurrentGroupKey(
                groupChat,
                recipientPeerId: sender,
                ownerOnly: true,
                resolveChat: resolveChat,
              );
              if (!synced && responders.isEmpty) return false;
            } catch (error) {
              enqueueError = error;
            }
          }
          final payload = outboundCodec.encodeGroupKeyRequestPayload(
            groupId: groupChat.peerId,
            ownerPeerId: ownerPeerId,
            failedMessageId: demand?.messageId ?? failedMessageId,
            // Old responders interpret an ahead-of-current report as a request
            // for conflict repair. Omit those optional fields on exact requests.
            currentKeyVersion: version == null ? reportedVersion : null,
            requestedKeyVersion: version,
            failedSenderPeerId: sender,
            currentKeyFingerprint: current == null || version != null
                ? null
                : keyFingerprint(current.keyBase64),
          );
          for (var index = 0; index < responders.length; index += 1) {
            final peerId = responders[index];
            // Queue errors must remain observable, not trigger an immediate
            // new reliable control/push for every failed incoming message.
            try {
              await facade.sendControlMessage(
                peerId,
                kind: 'groupKeyRequest',
                text: payload,
              );
            } catch (error) {
              enqueueError ??= error;
              continue;
            }
            await _sendSilentDirectWakeUp(
              peerId: peerId,
              messageId:
                  'group-key-request:${groupChat.peerId}:${now.microsecondsSinceEpoch}:$index',
              groupId: groupChat.peerId,
              checkpoint: DiagnosticCheckpoint.groupKeyRequest,
              epoch: version ?? reportedVersion,
            );
          }
          if (enqueueError != null) throw enqueueError;
          return true;
        },
        attempt: active.attempts,
        checkpoint: DiagnosticCheckpoint.groupKeyRequest,
        captureFailure: true,
        outcome: (queued) =>
            queued ? DiagnosticResult.success : DiagnosticResult.deferred,
        reason: (queued) =>
            queued ? DiagnosticReason.none : DiagnosticReason.retryRequired,
      );
    } catch (_) {
      // The trace captured the classified failure. Existing durable delivery
      // retains queued controls; this bounded window owns only new requests.
      return false;
    } finally {
      active.inFlight = false;
      if (active.exact.isNotEmpty) onDeliveryPending?.call();
    }
  }

  void forgetRecoveredVersion(String groupId, int version) {
    _keyRecovery[groupId]?.forget(version);
  }

  Future<void> requestBlobKey(Chat? chat, int version) async {
    if (chat != null) {
      await requestCurrentGroupKey(
        chat,
        failedMessageId: nextLocalMessageId(),
        requestedKeyVersion: version,
      );
    }
  }

  Future<bool> hasOrRequestBlobKey(
    String groupId,
    int version,
    Chat? chat,
  ) async {
    if (await groupKeyService.loadKey(groupId, version) != null) return true;
    await requestBlobKey(chat, version);
    return false;
  }

  void _deferRecovery(_GroupKeyRecoveryWindow state, DiagnosticReason reason) {
    if (state.lastDeferred == reason) return;
    state.lastDeferred = reason;
    state.context.event(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.recovery,
      DiagnosticResult.deferred,
      reason: reason,
      attempt: state.attempts,
      retryable: true,
      checkpoint: DiagnosticCheckpoint.groupKeyRequest,
    );
  }

  /// Resend an existing key to an authorized requester. An exact request
  /// requires a recorded grant for its particular version.
  Future<bool> resendCurrentGroupKey(
    Chat groupChat, {
    required String recipientPeerId,
    bool ownerOnly = false,
    int? requestedKeyVersion,
    Chat? Function()? resolveChat,
  }) async {
    final context = _diagnostic ?? AppFileLogger.context;
    final expectedOwner = groupChat.ownerPeerId;
    final checkpoint = ownerOnly
        ? DiagnosticCheckpoint.groupKeySenderSync
        : requestedKeyVersion != null
        ? DiagnosticCheckpoint.groupKeyHistoricalRead
        : DiagnosticCheckpoint.groupKeyResponse;
    final current = await context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.read,
      () async {
        if (requestedKeyVersion == null) {
          return groupKeyService.loadCurrentKeyPair(groupChat.peerId);
        }
        final key = await groupKeyService.deliveryStore?.authorizedKey(
          groupChat.peerId,
          requestedKeyVersion,
          recipientPeerId,
        );
        return key == null
            ? null
            : (keyBase64: key, version: requestedKeyVersion);
      },
      checkpoint: checkpoint,
      outcome: (pair) => pair == null || pair.keyBase64.isEmpty
          ? DiagnosticResult.deferred
          : DiagnosticResult.success,
      reason: (pair) => pair == null || pair.keyBase64.isEmpty
          ? (requestedKeyVersion == null
                ? DiagnosticReason.groupKeyUnavailable
                : DiagnosticReason.permissionDenied)
          : DiagnosticReason.none,
    );
    if (current == null || current.keyBase64.isEmpty) {
      return false;
    }
    final chat = resolveChat == null ? groupChat : resolveChat();
    if (chat == null ||
        !chat.isGroup ||
        !chat.memberPeerIds.contains(facade.peerId) ||
        !chat.memberPeerIds.contains(recipientPeerId) ||
        chat.ownerPeerId != expectedOwner ||
        !(ownerOnly
            ? chat.isOwner(facade.peerId)
            : chat.canModerate(facade.peerId))) {
      context.event(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.validation,
        DiagnosticResult.deferred,
        checkpoint: checkpoint,
        reason: DiagnosticReason.permissionDenied,
      );
      return false;
    }
    await context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.dispatch,
      () => sendGroupKeyToRecipients(
        chat,
        [recipientPeerId],
        groupKeyBase64: current.keyBase64,
        keyVersion: current.version,
        requireEnqueue: true,
        requested: true,
      ),
      checkpoint: checkpoint,
    );
    return true;
  }

  String _repairMembership(Chat chat) {
    final members = chat.memberPeerIds.map((v) => v.trim()).toSet().toList()
      ..sort();
    return jsonEncode([chat.ownerPeerId?.trim(), members]);
  }

  /// Handles a validated, encrypted request in the owner's regular runtime.
  /// A retry after a partial fanout can distribute the already committed key.
  Future<bool> recoverGroupKeyForMember(
    Chat chat, {
    required String requesterPeerId,
    required int reportedVersion,
    String? reportedFingerprint,
    required Chat? Function() resolveChat,
  }) async {
    if (!chat.isOwner(facade.peerId) ||
        requesterPeerId == facade.peerId ||
        !chat.memberPeerIds.contains(requesterPeerId) ||
        reportedVersion <= 0 ||
        reportedVersion >= GroupKeyService.maxSafeKeyVersion) {
      return false;
    }
    final context = _diagnostic ?? AppFileLogger.context;
    final now = _now();
    _repairWindows.removeWhere(
      (_, window) => !window.inFlight && !now.isBefore(window.expiresAt),
    );
    var deferReason = DiagnosticReason.groupKeyAlreadyCurrent;
    return context.trace<bool>(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.recovery,
      () async {
        var window = _repairWindows[chat.peerId];
        if (window == null) {
          if (_repairWindows.length >= _maxRecoveryGroups) {
            throw const GroupKeyRepairException(
              DiagnosticReason.boundedStateLimitExceeded,
            );
          }
          window = _GroupKeyRepairWindow(now.add(_recoveryWindow));
          _repairWindows[chat.peerId] = window;
        }
        if (window.inFlight) {
          throw const GroupKeyRepairException(
            DiagnosticReason.groupKeyRepairInFlight,
          );
        }
        window.inFlight = true;
        final membership = _repairMembership(chat);
        Chat currentChat() {
          final current = resolveChat();
          if (current == null ||
              !current.isGroup ||
              !current.isOwner(facade.peerId) ||
              !current.memberPeerIds.contains(facade.peerId) ||
              membership != _repairMembership(current)) {
            throw const GroupKeyRepairException(
              DiagnosticReason.groupKeyRepairMembershipChanged,
            );
          }
          return current;
        }

        try {
          final current = await groupKeyService.loadCurrentKeyPair(chat.peerId);
          currentChat();
          if (current == null) {
            throw GroupKeyUnavailableException(chat.peerId);
          }
          final versionDelta = reportedVersion - current.version;
          if (versionDelta > _maxRecoveryVersionAdvance) {
            deferReason = DiagnosticReason.groupKeyRepairVersionJump;
            return false;
          }
          final conflictingKey =
              versionDelta == 0 &&
              reportedFingerprint != null &&
              reportedFingerprint != keyFingerprint(current.keyBase64);
          final rotate = versionDelta > 0 || conflictingKey;
          if (!rotate &&
              (versionDelta == 0 ||
                  (window.distributedVersion == current.version &&
                      window.distributedMembership == membership))) {
            return false;
          }
          final lastRotation = window.lastRotationAt;
          if (rotate &&
              lastRotation != null &&
              now.difference(lastRotation) < _recoveryCooldown) {
            throw const GroupKeyRepairException(
              DiagnosticReason.groupKeyRepairCooldown,
            );
          }

          final pair = rotate
              ? await rotateGroupKeyLocally(
                  currentChat(),
                  minimumVersion: reportedVersion + 1,
                )
              : GroupKeyRotationResult(
                  keyBase64: current.keyBase64,
                  version: current.version,
                );
          if (rotate) window.lastRotationAt = _now();

          for (final recipient in collectGroupRecipients(currentChat())) {
            final targetChat = currentChat();
            await sendGroupKeyToRecipients(
              targetChat,
              [recipient],
              groupKeyBase64: pair.keyBase64,
              keyVersion: pair.version,
              requireEnqueue: true,
            );
          }
          window.distributedVersion = pair.version;
          window.distributedMembership = membership;
          window.expiresAt = _now().add(_recoveryWindow);
          return true;
        } finally {
          window.inFlight = false;
        }
      },
      checkpoint: DiagnosticCheckpoint.groupKeyRepair,
      outcome: (handled) =>
          handled ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (handled) => handled ? DiagnosticReason.none : deferReason,
    );
  }

  static String keyFingerprint(String keyBase64) =>
      groupKeyFingerprint(keyBase64);

  Future<void> sendGroupKeyToRecipients(
    Chat groupChat,
    List<String> recipients, {
    String? groupKeyBase64,
    int? keyVersion,
    bool requireEnqueue = false,
    bool requested = false,
  }) async {
    // Capture material and version together, including across NSE updates.
    final String groupKey;
    final int resolvedVersion;
    if (groupKeyBase64 != null && keyVersion != null) {
      groupKey = groupKeyBase64;
      resolvedVersion = keyVersion;
    } else {
      if (groupKeyBase64 == null) await ensureGroupKey(groupChat);
      final pair = await groupKeyService.loadCurrentKeyPair(groupChat.peerId);
      if (pair == null ||
          (groupKeyBase64 != null && pair.keyBase64 != groupKeyBase64) ||
          (keyVersion != null && pair.version != keyVersion)) {
        throw GroupKeyUnavailableException(groupChat.peerId);
      }
      groupKey = pair.keyBase64;
      resolvedVersion = pair.version;
    }
    if (resolvedVersion <= 0 ||
        resolvedVersion > GroupKeyService.maxSafeKeyVersion) {
      throw GroupKeyUnavailableException(groupChat.peerId);
    }
    if (!groupChat.canModerate(facade.peerId) ||
        !groupChat.memberPeerIds.contains(facade.peerId)) {
      throw const GroupKeyRepairException(DiagnosticReason.permissionDenied);
    }
    final ledger = groupKeyService.deliveryStore;
    final targets = recipients
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty && item != facade.peerId)
        .toSet()
        .toList(growable: false);
    Object? enqueueFailure;
    for (var index = 0; index < targets.length; index += 1) {
      final peerId = targets[index];
      if (!groupChat.memberPeerIds.contains(peerId)) continue;
      try {
        final item = (
          groupId: groupChat.peerId,
          version: resolvedVersion,
          peer: peerId,
          fingerprint: keyFingerprint(groupKey),
          ack: false,
        );
        final authorized = await ledger?.authorizedKey(
          groupChat.peerId,
          resolvedVersion,
          peerId,
        );
        if (ledger != null && authorized == groupKey) {
          await _deliver(groupChat, item, requested: requested);
          continue;
        }
        final current = await groupKeyService.loadCurrentKeyPair(
          groupChat.peerId,
        );
        if (current?.version != resolvedVersion ||
            current?.keyBase64 != groupKey ||
            ledger != null &&
                (await ledger.hasEpoch(groupChat.peerId, resolvedVersion) ||
                    !await ledger.admits(
                      groupChat.peerId,
                      resolvedVersion,
                      groupChat.memberPeerIds.toSet(),
                    ))) {
          throw const GroupKeyRepairException(
            DiagnosticReason.permissionDenied,
          );
        }
        final payload = outboundCodec.encodeGroupKeyPayload(
          groupChat: groupChat,
          groupKeyBase64: groupKey,
          keyVersion: resolvedVersion,
        );
        await facade.sendControlMessage(
          peerId,
          kind: 'groupKey',
          text: payload,
        );
      } catch (error) {
        (_diagnostic ?? AppFileLogger.context).event(
          DiagnosticEventCode.groupKeyRecovery,
          DiagnosticComponent.chat,
          DiagnosticStage.dispatch,
          DiagnosticResult.failed,
          checkpoint: DiagnosticCheckpoint.groupKeyResponse,
          reason: classifyDiagnosticError(error),
        );
        enqueueFailure ??= error;
        continue;
      }
      await _sendSilentDirectWakeUp(
        peerId: peerId,
        messageId:
            'group-key:${groupChat.peerId}:${DateTime.now().microsecondsSinceEpoch}:$index',
        groupId: groupChat.peerId,
        checkpoint: DiagnosticCheckpoint.groupKeyResponse,
        epoch: resolvedVersion,
      );
    }
    if (requireEnqueue && enqueueFailure != null) throw enqueueFailure;
  }

  Future<void> rotateGroupKey(
    Chat groupChat, {
    required List<String> recipients,
  }) async {
    await (_diagnostic ?? AppFileLogger.context).child().trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.operation,
      () async {
        final rotation = await rotateGroupKeyLocally(groupChat);
        await distributeGroupKey(
          groupChat,
          recipients: recipients,
          rotation: rotation,
        );
      },
      checkpoint: DiagnosticCheckpoint.groupKeyEpochGrant,
    );
  }

  Future<GroupKeyRotationResult> rotateGroupKeyLocally(
    Chat groupChat, {
    bool requirePending = false,
    bool creating = false,
    int? minimumVersion,
  }) async {
    return AppFileLogger.context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.admission,
      () async {
        final authority = rotationAuthority(groupChat);
        if (!groupChat.canManageParticipants(facade.peerId)) {
          throw const GroupKeyRepairException(
            DiagnosticReason.permissionDenied,
          );
        }
        final current = creating
            ? null
            : await readCurrentAuthority?.call(groupChat.peerId);
        if (!creating &&
            readCurrentAuthority != null &&
            (current == null ||
                !sameAuthority(authority, rotationAuthority(current)))) {
          throw const GroupKeyRepairException(
            DiagnosticReason.groupKeyRepairMembershipChanged,
          );
        }
        final rotation = await groupKeyService.rotateGroupKey(
          groupChat.peerId,
          issuer: facade.peerId,
          members: authority.members,
          minimumVersion: minimumVersion,
          requirePending: requirePending,
          authority: readCurrentAuthority == null ? null : authority,
          creating: creating,
        );
        onDeliveryPending?.call();
        return rotation;
      },
      checkpoint: DiagnosticCheckpoint.groupKeyOutgoingAdmission,
    );
  }

  static GroupKeyAuthority rotationAuthority(Chat chat) => (
    owner: chat.ownerPeerId ?? '',
    members: chat.memberPeerIds.toSet(),
    admins: chat.adminPeerIds.toSet(),
    revision: chat.delegationVersion,
  );

  static bool sameAuthority(
    GroupKeyAuthority before,
    GroupKeyAuthority after,
  ) =>
      before.owner == after.owner &&
      before.revision == after.revision &&
      before.members.length == after.members.length &&
      before.members.containsAll(after.members) &&
      before.admins.length == after.admins.length &&
      before.admins.containsAll(after.admins);

  Future<KeyDeliveryProgress> deliveryProgress(Chat chat) =>
      (_diagnostic ?? AppFileLogger.context).child().trace(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.read,
        () => _readDeliveryProgress(chat),
        checkpoint: DiagnosticCheckpoint.groupKeyDeliveryProjection,
      );

  Future<KeyDeliveryProgress> _readDeliveryProgress(Chat chat) async {
    if (!chat.isGroup ||
        !chat.memberPeerIds.contains(facade.peerId) ||
        !chat.canModerate(facade.peerId)) {
      throw const GroupKeyRepairException(DiagnosticReason.permissionDenied);
    }
    final members = chat.memberPeerIds.toSet();
    final progress =
        await groupKeyService.deliveryStore?.progress(chat.peerId, members) ??
        (
          version: groupKeyService.keyVersionForGroup(chat.peerId),
          members: members.length,
          confirmed: null,
        );
    if (!chat.canManageParticipants(facade.peerId)) {
      throw const GroupKeyRepairException(DiagnosticReason.permissionDenied);
    }
    return progress;
  }

  Future<void> _deliver(
    Chat chat,
    KeyDelivery item, {
    bool requested = false,
    bool Function()? canContinue,
  }) async {
    InboundExecution.current?.check();
    final ledger = groupKeyService.deliveryStore!;
    final context = (_diagnostic ?? AppFileLogger.context).child();
    final checkpoint = item.ack
        ? DiagnosticCheckpoint.groupKeyAckEnqueue
        : DiagnosticCheckpoint.groupKeyDeliveryRetry;
    final claim = await context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.admission,
      () => ledger.claim(
        item,
        _now().millisecondsSinceEpoch,
        requested: requested,
      ),
      checkpoint: checkpoint,
      outcome: (claim) =>
          claim == null ? DiagnosticResult.deferred : DiagnosticResult.success,
      reason: (claim) => claim == null
          ? DiagnosticReason.retryRequired
          : DiagnosticReason.none,
    );
    if (claim == null) return;
    onDeliveryPending?.call();
    await context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.dispatch,
      () async {
        try {
          if (canContinue?.call() == false) {
            throw const GroupKeyRepairException(
              DiagnosticReason.groupRecoveryBudgetExhausted,
            );
          }
          final key = item.ack
              ? await groupKeyService.loadKey(item.groupId, item.version)
              : await ledger.authorizedKey(
                  item.groupId,
                  item.version,
                  item.peer,
                );
          if (key == null ||
              keyFingerprint(key) != item.fingerprint ||
              !chat.memberPeerIds.contains(facade.peerId) ||
              !chat.memberPeerIds.contains(item.peer) ||
              !chat.canModerate(item.ack ? item.peer : facade.peerId)) {
            throw const GroupKeyRepairException(
              DiagnosticReason.permissionDenied,
            );
          }
          if (canContinue?.call() == false) {
            throw const GroupKeyRepairException(
              DiagnosticReason.groupRecoveryBudgetExhausted,
            );
          }
          await facade.sendControlMessage(
            item.peer,
            kind: item.ack ? 'groupKeyAck' : 'groupKey',
            text: item.ack
                ? outboundCodec.encodeGroupKeyAck(
                    item.groupId,
                    item.version,
                    item.fingerprint,
                  )
                : outboundCodec.encodeGroupKeyPayload(
                    groupChat: chat,
                    groupKeyBase64: key,
                    keyVersion: item.version,
                    requestAck: true,
                    issuedMembers: await ledger.epochMembers(
                      item.groupId,
                      item.version,
                      facade.peerId,
                    ),
                  ),
          );
          await ledger.finish(item, claim, queued: true);
        } catch (_) {
          if (InboundExecution.current?.canContinue != false &&
              canContinue?.call() != false) {
            await ledger.finish(item, claim, queued: false);
          }
          rethrow;
        }
      },
      checkpoint: checkpoint,
      attempt: claim,
    );
  }

  Future<void> acceptStoredKey(
    Chat chat,
    String source,
    int version,
    String key, {
    List<String>? issuedMembers,
  }) async {
    final ledger = groupKeyService.deliveryStore;
    if (ledger == null) return;
    final item = (
      groupId: chat.peerId,
      version: version,
      peer: source,
      fingerprint: keyFingerprint(key),
      ack: true,
    );
    final context = (_diagnostic ?? AppFileLogger.context).child();
    await context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.persist,
      () => ledger.verifyAndOweAck(
        item,
        key,
        issuedMembers: issuedMembers,
        localPeer: facade.peerId,
        localModerator: chat.canModerate(facade.peerId),
        observedMembers: chat.memberPeerIds.toSet(),
        otherModerators: collectGroupKeyRecoveryResponders(chat).toSet(),
      ),
      checkpoint: DiagnosticCheckpoint.groupKeyAckObligation,
    );
    onDeliveryPending?.call();
    onAcknowledgementsPending?.call();
  }

  Future<void> acknowledgeForNewModerators(Chat chat, Set<String> added) async {
    final ledger = groupKeyService.deliveryStore;
    if (ledger == null || added.isEmpty) return;
    await (_diagnostic ?? AppFileLogger.context).child().trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.persist,
      () => ledger.oweCurrentAcks(
        chat.peerId,
        facade.peerId,
        chat.memberPeerIds.toSet(),
        added,
      ),
      checkpoint: DiagnosticCheckpoint.groupKeyAckObligation,
    );
    onAcknowledgementsPending?.call();
  }

  /// One OS wake can submit a finite slice of durable ACKs, including work
  /// left by an earlier wake. Foreground and headless share the SQL claim.
  Future<void> drainAcknowledgements(
    Chat? Function(String) resolve,
    DateTime deadline,
  ) async {
    final ledger = groupKeyService.deliveryStore;
    if (ledger == null || !_now().isBefore(deadline)) return;
    final due = await ledger.due(
      _now().millisecondsSinceEpoch,
      limit: 8,
      acksOnly: true,
    );
    for (final item in due) {
      if (!_now().isBefore(deadline)) return;
      final chat = resolve(item.groupId);
      if (chat == null ||
          !chat.memberPeerIds.contains(facade.peerId) ||
          !chat.canManageParticipants(item.peer)) {
        await ledger.claim(item, _now().millisecondsSinceEpoch);
        continue;
      }
      await _retryDelivery(
        chat,
        item,
        canContinue: () => _now().isBefore(deadline),
      );
    }
  }

  Future<void> _retryDelivery(
    Chat chat,
    KeyDelivery item, {
    bool Function()? canContinue,
  }) async {
    try {
      await _deliver(chat, item, canContinue: canContinue);
    } catch (error) {
      (_diagnostic ?? AppFileLogger.context).event(
        DiagnosticEventCode.groupKeyRecovery,
        DiagnosticComponent.chat,
        DiagnosticStage.recovery,
        DiagnosticResult.deferred,
        checkpoint: DiagnosticCheckpoint.groupKeyDeliveryRetry,
        reason: classifyDiagnosticError(error),
        retryable: true,
      );
    }
  }

  Future<Duration?> retryDeliveries(Chat? Function(String) resolve) async {
    final ledger = groupKeyService.deliveryStore;
    if (ledger == null) return null;
    var recoveryWork = 0;
    for (final entry in _keyRecovery.entries.toList()) {
      final state = entry.value;
      state.expireDemands(_now());
      final version = state.nextVersion;
      if (version == null ||
          state.inFlight ||
          _now().isBefore(_recoveryDue(state))) {
        continue;
      }
      final chat = resolve(entry.key);
      if (chat == null ||
          !chat.memberPeerIds.contains(facade.peerId) ||
          collectGroupKeyRecoveryResponders(chat).isEmpty) {
        for (final pending in state.exact.keys.toList()) {
          state.forget(pending);
        }
        continue;
      }
      final request = state.exact[version]!;
      await requestCurrentGroupKey(
        chat,
        failedMessageId: request.messageId,
        failedSenderPeerId: request.sender,
        requestedKeyVersion: version,
      );
      if (++recoveryWork == 16) break;
    }
    for (final item in await ledger.due(_now().millisecondsSinceEpoch)) {
      final chat = resolve(item.groupId);
      if (chat == null || !chat.memberPeerIds.contains(item.peer)) {
        await ledger.claim(item, _now().millisecondsSinceEpoch);
        continue;
      }
      await _retryDelivery(chat, item);
    }
    var next = await ledger.nextAttempt();
    for (final state in _keyRecovery.values) {
      if (state.exact.isEmpty || state.inFlight) continue;
      final due = _recoveryDue(state).millisecondsSinceEpoch;
      if (next == null || due < next) next = due;
    }
    return next == null
        ? null
        : Duration(
            milliseconds: (next - _now().millisecondsSinceEpoch).clamp(
              1000,
              Duration.millisecondsPerDay,
            ),
          );
  }

  static DateTime _recoveryDue(_GroupKeyRecoveryWindow state) =>
      state.attempts >= _maxRecoveryAttempts
      ? state.expiresAt
      : state.nextAttemptAt ?? state.expiresAt;

  Future<void> distributeGroupKey(
    Chat groupChat, {
    required List<String> recipients,
    required GroupKeyRotationResult rotation,
  }) async {
    await sendGroupKeyToRecipients(
      groupChat,
      recipients,
      groupKeyBase64: rotation.keyBase64,
      keyVersion: rotation.version,
    );
  }

  Future<void> syncGroupMembershipWithRelay(
    Chat groupChat, {
    bool rotateDelegations = false,
    bool requireSuccess = false,
    String? memberAction,
    List<String> changedPeerIds = const <String>[],
    List<String>? proposedMembers,
  }) async {
    final ownerPeerId = (groupChat.ownerPeerId ?? '').trim();
    if (ownerPeerId.isEmpty) {
      if (requireSuccess) throw StateError('Group key authority unavailable');
      return;
    }
    final isOwner = ownerPeerId == facade.peerId;
    var delegation = isOwner ? null : groupChat.adminDelegations[facade.peerId];
    if (!isOwner &&
        memberAction != null &&
        !await _isUsableDelegation(groupChat, delegation)) {
      await _requestAndAwaitAdminDelegation(groupChat);
      delegation = groupChat.adminDelegations[facade.peerId];
    }
    if (!isOwner && memberAction == null) return;
    if (!isOwner && !await _isUsableDelegation(groupChat, delegation)) {
      developer.log(
        'group membership sync blocked group=${groupChat.peerId} '
        'action=${memberAction ?? 'none'} role=admin '
        'delegationVersion=${groupChat.delegationVersion} '
        'delegationPresent=false relayAuthorization=not-sent',
        name: 'chat',
      );
      if (requireSuccess) {
        throw StateError('Missing group administrator delegation');
      }
      return;
    }
    final members = <String>{
      ...(proposedMembers ?? groupChat.memberPeerIds)
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty),
      facade.peerId,
    }.toList(growable: false)..sort();
    Future<void> update() => facade.updateRelayGroupMembers(
      groupId: groupChat.peerId,
      ownerPeerId: ownerPeerId,
      memberPeerIds: members,
      delegationVersion: rotateDelegations ? groupChat.delegationVersion : null,
      adminPeerIds: rotateDelegations
          ? groupChat.adminPeerIds
          : const <String>[],
      memberAction: memberAction,
      changedPeerIds: changedPeerIds,
      adminDelegation: delegation,
      requireConfirmation: requireSuccess,
    );
    try {
      try {
        await update();
      } on RelayAdminDelegationRejected {
        if (isOwner ||
            memberAction == null ||
            !groupChat.canManageParticipants(facade.peerId)) {
          rethrow;
        }
        // Only an authenticated owner response can refill this slot.
        groupChat.adminDelegations = {...groupChat.adminDelegations}
          ..remove(facade.peerId);
        await _requestAndAwaitAdminDelegation(groupChat);
        delegation = groupChat.adminDelegations[facade.peerId];
        if (!groupChat.canManageParticipants(facade.peerId) ||
            !await _isUsableDelegation(groupChat, delegation)) {
          rethrow;
        }
        await update();
      }
      developer.log(
        'group membership sync result group=${groupChat.peerId} '
        'action=${memberAction ?? 'none'} '
        'role=${isOwner ? 'owner' : 'admin'} '
        'delegationVersion=${groupChat.delegationVersion} '
        'delegationPresent=${delegation != null} relayAuthorization=accepted',
        name: 'chat',
      );
    } catch (error) {
      developer.log(
        'group membership sync failed group=${groupChat.peerId} '
        'action=${memberAction ?? 'none'} '
        'role=${isOwner ? 'owner' : 'admin'} '
        'delegationVersion=${groupChat.delegationVersion} '
        'delegationPresent=${delegation != null} '
        'relayAuthorization=${error.toString().contains('authorization-rejected') ? 'rejected' : 'failed'}',
        name: 'chat',
      );
      if (rotateDelegations || requireSuccess) rethrow;
    }
  }

  Future<bool> _isUsableDelegation(
    Chat groupChat,
    Map<String, dynamic>? token,
  ) => GroupAdminDelegationValidator.isUsable(
    token,
    groupId: groupChat.peerId,
    adminPeerId: facade.peerId,
    delegationVersion: groupChat.delegationVersion,
  );

  Future<void> _requestAndAwaitAdminDelegation(Chat groupChat) async {
    final ownerPeerId = (groupChat.ownerPeerId ?? '').trim();
    if (ownerPeerId.isEmpty || ownerPeerId == facade.peerId) return;
    if (!groupChat.adminPeerIds.contains(facade.peerId)) return;

    final now = DateTime.now();
    final last = _lastDelegationRequestAt[groupChat.peerId];
    if (last == null || now.difference(last) >= delegationRequestCooldown) {
      _lastDelegationRequestAt[groupChat.peerId] = now;
      final payload = outboundCodec.encodeGroupMembersPayload(
        groupChat: groupChat,
        action: 'delegation_request',
        changedPeerIds: <String>[facade.peerId],
      );
      developer.log(
        'group admin delegation recovery request group=${groupChat.peerId} '
        'owner=$ownerPeerId version=${groupChat.delegationVersion}',
        name: 'chat',
      );
      await _sendControl(ownerPeerId, kind: 'groupMembers', payload: payload);
      await _sendSilentDirectWakeUp(
        peerId: ownerPeerId,
        messageId:
            'group-delegation-request:${groupChat.peerId}:${DateTime.now().microsecondsSinceEpoch}',
        groupId: groupChat.peerId,
        checkpoint: DiagnosticCheckpoint.groupDelegationRequest,
        epoch: groupChat.delegationVersion,
      );
    }

    final deadline = DateTime.now().add(delegationRecoveryTimeout);
    while (true) {
      if (await _isUsableDelegation(
        groupChat,
        groupChat.adminDelegations[facade.peerId],
      )) {
        developer.log(
          'group admin delegation recovery success group=${groupChat.peerId} '
          'version=${groupChat.delegationVersion}',
          name: 'chat',
        );
        return;
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        break;
      }
      await Future<void>.delayed(
        remaining < _delegationRecoveryPollInterval
            ? remaining
            : _delegationRecoveryPollInterval,
      );
    }
    developer.log(
      'group admin delegation recovery timeout group=${groupChat.peerId} '
      'version=${groupChat.delegationVersion}',
      name: 'chat',
    );
  }

  Future<void> sendGroupInvites(
    Chat groupChat, {
    List<String>? recipients,
    bool requireQueued = false,
  }) async {
    final targetRecipients = (recipients ?? groupChat.memberPeerIds)
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty && item != facade.peerId)
        .toSet()
        .toList(growable: false);
    if (targetRecipients.isEmpty) {
      return;
    }

    final allMembers = <String>{
      ...groupChat.memberPeerIds
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty),
      facade.peerId,
    }.toList(growable: false);
    final payload = outboundCodec.encodeGroupInvitePayload(
      groupId: groupChat.peerId,
      groupName: groupChat.name,
      memberPeerIds: allMembers,
      ownerPeerId: groupChat.ownerPeerId ?? facade.peerId,
      adminPeerIds: groupChat.isOwner(facade.peerId)
          ? groupChat.adminPeerIds
          : null,
      delegationVersion: groupChat.isOwner(facade.peerId)
          ? groupChat.delegationVersion
          : null,
      adminDelegation: groupChat.isOwner(facade.peerId)
          ? null
          : groupChat.adminDelegations[facade.peerId],
    );

    Object? enqueueFailure;
    for (var i = 0; i < targetRecipients.length; i++) {
      final recipient = targetRecipients[i];
      final messageId = 'invite:${groupChat.peerId}:${nextLocalMessageId()}:$i';
      try {
        developer.log(
          'group invite send start group=${groupChat.peerId} recipient=$recipient messageId=$messageId',
          name: 'chat',
        );
        await facade.sendControlMessage(
          recipient,
          kind: 'groupInvite',
          text: payload,
        );
        developer.log(
          'group invite send queued group=${groupChat.peerId} recipient=$recipient messageId=$messageId',
          name: 'chat',
        );
        await _sendSilentDirectWakeUp(
          peerId: recipient,
          messageId: messageId,
          groupId: groupChat.peerId,
          checkpoint: DiagnosticCheckpoint.groupInviteWake,
          epoch: groupChat.delegationVersion,
        );
      } catch (error) {
        (_diagnostic ?? AppFileLogger.context).event(
          DiagnosticEventCode.chatSend,
          DiagnosticComponent.chat,
          DiagnosticStage.dispatch,
          DiagnosticResult.failed,
          reason: classifyDiagnosticError(error),
          checkpoint: DiagnosticCheckpoint.chatControlGroupInvite,
        );
        enqueueFailure ??= error;
      }
    }
    if (requireQueued && enqueueFailure != null) throw enqueueFailure;
  }

  Future<void> broadcastGroupMembersUpdate({
    required Chat groupChat,
    required List<String> recipients,
    required String action,
    required List<String> changedPeerIds,
    bool requireQueued = false,
    int? membershipVersion,
    String? avatarBlobId,
    String? avatarMimeType,
    int? avatarFileSizeBytes,
    int? avatarUpdatedAtMs,
  }) async {
    final payload = outboundCodec.encodeGroupMembersPayload(
      groupChat: groupChat,
      action: action,
      changedPeerIds: changedPeerIds,
      membershipVersion: membershipVersion,
      avatarBlobId: avatarBlobId,
      avatarMimeType: avatarMimeType,
      avatarFileSizeBytes: avatarFileSizeBytes,
      avatarUpdatedAtMs: avatarUpdatedAtMs,
    );
    final targets = recipients
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty && item != facade.peerId)
        .toSet()
        .toList(growable: false);
    final decodedPushPayload = outboundCodec.decodeGroupMembersPayloadForPush(
      payload,
    );
    // This is routing metadata for the silent wake-up, not a replacement for
    // the reliable control. The receiver needs it to apply the same authority
    // checks when FCM arrives before its relay poll.
    final pushPayload = decodedPushPayload == null
        ? null
        : <String, dynamic>{
            ...decodedPushPayload,
            'senderPeerId': facade.peerId,
          };
    Object? enqueueFailure;
    for (var index = 0; index < targets.length; index += 1) {
      final peerId = targets[index];
      if (requireQueued) {
        try {
          await (_diagnostic ?? AppFileLogger.context).trace(
            DiagnosticEventCode.chatSend,
            DiagnosticComponent.chat,
            DiagnosticStage.dispatch,
            () => facade.sendControlMessage(
              peerId,
              kind: 'groupMembers',
              text: payload,
            ),
            checkpoint: DiagnosticCheckpoint.chatControlGroupMembers,
          );
        } catch (error) {
          enqueueFailure ??= error;
          continue;
        }
      } else {
        await _sendControl(peerId, kind: 'groupMembers', payload: payload);
      }
      if (pushPayload != null) {
        await _sendSilentDirectWakeUp(
          peerId: peerId,
          messageId:
              'group-members:${groupChat.peerId}:${DateTime.now().microsecondsSinceEpoch}:$index',
          groupId: groupChat.peerId,
          groupMembers: pushPayload,
        );
      }
    }
    if (enqueueFailure != null) throw enqueueFailure;
  }

  Future<void> _sendControl(
    String peerId, {
    required String kind,
    required String payload,
  }) async {
    try {
      await facade.sendControlMessage(peerId, kind: kind, text: payload);
    } catch (error) {
      developer.log(
        'group control send failed kind=$kind recipient=$peerId error=$error',
        name: 'chat',
      );
    }
  }

  Future<void> _sendSilentDirectWakeUp({
    required String peerId,
    required String messageId,
    required String groupId,
    DiagnosticCheckpoint checkpoint = DiagnosticCheckpoint.groupMembersWake,
    int epoch = 0,
    Map<String, dynamic>? groupMembers,
  }) async {
    final context = _diagnostic ?? AppFileLogger.context;
    _ControlWakeWindow? wake;
    // Pure wake hints can be coalesced; inline membership authority payloads
    // retain their original delivery. Reliable controls are never discarded.
    if (groupMembers == null) {
      final now = _now();
      _controlWakes.removeWhere(
        (_, value) => !value.inFlight && !now.isBefore(value.nextAt),
      );
      final key = (groupId, peerId, checkpoint, epoch);
      wake = _controlWakes[key];
      if (wake != null) {
        final reason = wake.inFlight
            ? DiagnosticReason.controlWakeInFlight
            : DiagnosticReason.controlWakeCooldown;
        if (wake.lastDeferred != reason) {
          wake.lastDeferred = reason;
          context.event(
            DiagnosticEventCode.groupControlWake,
            DiagnosticComponent.chat,
            DiagnosticStage.dispatch,
            DiagnosticResult.deferred,
            reason: reason,
            checkpoint: checkpoint,
            retryable: true,
          );
        }
        return;
      }
      if (_controlWakes.length >= 1024) {
        if (_lastWakeCapacityReport == null ||
            now.difference(_lastWakeCapacityReport!) >= _recoveryCooldown) {
          _lastWakeCapacityReport = now;
          context.event(
            DiagnosticEventCode.groupControlWake,
            DiagnosticComponent.chat,
            DiagnosticStage.dispatch,
            DiagnosticResult.deferred,
            reason: DiagnosticReason.boundedStateLimitExceeded,
            checkpoint: checkpoint,
          );
        }
        return;
      }
      wake = _ControlWakeWindow(now.add(_recoveryCooldown));
      _controlWakes[key] = wake;
    }
    try {
      await context.trace(
        DiagnosticEventCode.groupControlWake,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        () => facade.sendDirectPushEvent(
          directPeerId: peerId,
          messageId: messageId,
          data: <String, dynamic>{
            'type': groupMembers == null
                ? 'direct_update'
                : 'group_members_update',
            // Legacy clients need a direct_update wake-up to fetch the reliable
            // control message. It must never be promoted to a visible alert.
            'wakeUpOnly': true,
            'purpose': 'control_wakeup',
            'directPeerId': peerId,
            'groupId': groupId,
            if ((checkpoint == DiagnosticCheckpoint.groupKeyResponse ||
                    checkpoint == DiagnosticCheckpoint.groupKeyDeliveryRetry ||
                    checkpoint == DiagnosticCheckpoint.groupKeyAckEnqueue) &&
                epoch > 0 &&
                epoch <= GroupKeyService.maxSafeKeyVersion)
              'keyVersion': epoch,
            'groupMembers': ?groupMembers,
          },
        ),
        checkpoint: checkpoint,
        captureFailure: true,
      );
    } catch (_) {
      // The protected trace already recorded the classified wake failure.
    } finally {
      if (wake != null) wake.inFlight = false;
    }
  }

  Future<void> broadcastGroupChatDelete(Chat groupChat) async {
    final recipients = <String>{...collectGroupRecipients(groupChat)};
    final ownerPeerId = groupChat.ownerPeerId?.trim();
    if (ownerPeerId != null &&
        ownerPeerId.isNotEmpty &&
        ownerPeerId != facade.peerId) {
      recipients.add(ownerPeerId);
    }
    if (recipients.isEmpty) {
      return;
    }

    final payload = outboundCodec.encodeGroupChatDeletePayload(groupChat);
    for (final peerId in recipients) {
      try {
        await facade.sendControlMessage(
          peerId,
          kind: 'groupChatDelete',
          text: payload,
        );
      } catch (error) {
        developer.log(
          'group chat delete send failed group=${groupChat.peerId} recipient=$peerId error=$error',
          name: 'chat',
        );
      }
    }
  }

  Future<void> sendGroupLeaveBeforeLocalDelete(Chat groupChat) async {
    final selfPeerId = facade.peerId;
    final remainingMembers = groupChat.memberPeerIds
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty && item != selfPeerId)
        .toSet()
        .toList(growable: false);
    remainingMembers.sort();

    final recipients = <String>{...remainingMembers};
    final ownerPeerId = groupChat.ownerPeerId?.trim();
    if (ownerPeerId != null &&
        ownerPeerId.isNotEmpty &&
        ownerPeerId != selfPeerId) {
      recipients.add(ownerPeerId);
      if (!remainingMembers.contains(ownerPeerId)) {
        remainingMembers.add(ownerPeerId);
        remainingMembers.sort();
      }
    }
    if (recipients.isEmpty) {
      return;
    }

    final payload = outboundCodec.encodeGroupMembersPayload(
      groupChat: groupChat,
      action: 'leave',
      changedPeerIds: <String>[selfPeerId],
      memberPeerIds: remainingMembers,
    );
    for (final peerId in recipients) {
      try {
        await facade.sendControlMessage(
          peerId,
          kind: 'groupMembers',
          text: payload,
        );
      } catch (error) {
        developer.log(
          'group leave send failed group=${groupChat.peerId} recipient=$peerId error=$error',
          name: 'chat',
        );
      }
    }
  }
}
