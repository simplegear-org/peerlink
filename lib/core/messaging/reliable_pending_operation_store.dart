// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../runtime/storage_service.dart';
import '../relay/relay_models.dart';
import 'reliable_envelope_retention.dart';

enum ReliablePendingOperationKind { directPayload, groupPayload, groupMembers }

class ReliablePendingOperation {
  final String operationId;
  final ReliablePendingOperationKind kind;
  final String? targetId;
  final Map<String, dynamic>? payload;
  final List<String>? recipients;
  final String? messageId;
  final bool forcePlain;
  final String? groupId;
  final String? ownerPeerId;
  final List<String>? memberPeerIds;
  final int? ttlSeconds;
  final int? delegationVersion;
  final List<String>? adminPeerIds;
  final String? memberAction;
  final List<String>? changedPeerIds;
  final Map<String, dynamic>? adminDelegation;
  int attempts = 0;
  int nextAttemptMs = 0;
  RelayEnvelope? signedKeyEnvelope;

  bool get isKeyDelivery =>
      kind == ReliablePendingOperationKind.directPayload &&
      isGroupKeyDeliveryControl(payload?['kind']);

  int? get keyDeadlineMs {
    if (!isKeyDelivery) return null;
    final envelope = signedKeyEnvelope;
    if (envelope != null) {
      return envelope.timestampMs + envelope.ttlSeconds * 1000;
    }
    final sentAt = payload?['sentAtMs'];
    return sentAt is int ? sentAt + reliableGroupKeyTtlSeconds * 1000 : null;
  }

  ReliablePendingOperation.directOrGroupPayload({
    required this.operationId,
    required this.targetId,
    required this.payload,
    required ReliablePendingOperationKind operationKind,
    required this.recipients,
    required this.messageId,
    required this.forcePlain,
  }) : kind = operationKind,
       groupId = null,
       ownerPeerId = null,
       memberPeerIds = null,
       ttlSeconds = null,
       delegationVersion = null,
       adminPeerIds = null,
       memberAction = null,
       changedPeerIds = null,
       adminDelegation = null;

  ReliablePendingOperation.groupMembers({
    required this.operationId,
    required this.groupId,
    required this.ownerPeerId,
    required this.memberPeerIds,
    required this.ttlSeconds,
    this.delegationVersion,
    this.adminPeerIds,
    this.memberAction,
    this.changedPeerIds,
    this.adminDelegation,
  }) : kind = ReliablePendingOperationKind.groupMembers,
       targetId = null,
       payload = null,
       recipients = null,
       messageId = null,
       forcePlain = false;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'operationId': operationId,
    'kind': kind.name,
    'targetId': targetId,
    'payload': payload,
    'recipients': recipients,
    'messageId': messageId,
    'forcePlain': forcePlain,
    'groupId': groupId,
    'ownerPeerId': ownerPeerId,
    'memberPeerIds': memberPeerIds,
    'ttlSeconds': ttlSeconds,
    'delegationVersion': delegationVersion,
    'adminPeerIds': adminPeerIds,
    'memberAction': memberAction,
    'changedPeerIds': changedPeerIds,
    'adminDelegation': adminDelegation,
    'attempts': attempts,
    'nextAttemptMs': nextAttemptMs,
    'signedKeyEnvelope': ?signedKeyEnvelope?.toJson(),
  };

  static ReliablePendingOperation? fromJson(Map<String, dynamic> json) {
    final kindRaw = json['kind'];
    final operationId = json['operationId'];
    if (kindRaw is! String || operationId is! String) {
      return null;
    }
    final kind = ReliablePendingOperationKind.values.where(
      (value) => value.name == kindRaw,
    );
    if (kind.isEmpty) {
      return null;
    }
    final resolvedKind = kind.first;
    final attempts = json['attempts'];
    final nextAttemptMs = json['nextAttemptMs'];
    ReliablePendingOperation operation;
    switch (resolvedKind) {
      case ReliablePendingOperationKind.directPayload:
      case ReliablePendingOperationKind.groupPayload:
        final targetId = json['targetId'];
        final payload = json['payload'];
        if (targetId is! String || payload is! Map) {
          return null;
        }
        operation = ReliablePendingOperation.directOrGroupPayload(
          operationId: operationId,
          targetId: targetId,
          payload: Map<String, dynamic>.from(payload),
          operationKind: resolvedKind,
          recipients: json['recipients'] is List
              ? (json['recipients'] as List).whereType<String>().toList(
                  growable: false,
                )
              : null,
          messageId: json['messageId'] as String?,
          forcePlain: json['forcePlain'] == true,
        );
      case ReliablePendingOperationKind.groupMembers:
        final groupId = json['groupId'];
        final ownerPeerId = json['ownerPeerId'];
        final memberPeerIds = json['memberPeerIds'];
        final ttlSeconds = json['ttlSeconds'];
        if (groupId is! String ||
            ownerPeerId is! String ||
            memberPeerIds is! List ||
            ttlSeconds is! int) {
          return null;
        }
        operation = ReliablePendingOperation.groupMembers(
          operationId: operationId,
          groupId: groupId,
          ownerPeerId: ownerPeerId,
          memberPeerIds: memberPeerIds.whereType<String>().toList(
            growable: false,
          ),
          ttlSeconds: ttlSeconds,
          delegationVersion: json['delegationVersion'] as int?,
          adminPeerIds: (json['adminPeerIds'] as List?)
              ?.whereType<String>()
              .toList(growable: false),
          memberAction: json['memberAction'] as String?,
          changedPeerIds: (json['changedPeerIds'] as List?)
              ?.whereType<String>()
              .toList(growable: false),
          adminDelegation: json['adminDelegation'] is Map
              ? Map<String, dynamic>.from(json['adminDelegation'] as Map)
              : null,
        );
    }
    operation.attempts = attempts is int ? attempts : 0;
    operation.nextAttemptMs = nextAttemptMs is int ? nextAttemptMs : 0;
    final sealed = json['signedKeyEnvelope'];
    if (sealed != null) {
      if (sealed is! Map<String, dynamic>) {
        throw const FormatException('Invalid signed key envelope');
      }
      operation.signedKeyEnvelope = RelayEnvelope.fromJson(sealed);
    }
    return operation;
  }

  void registerFailure() {
    attempts += 1;
    final backoffSeconds = isKeyDelivery
        ? (5 << (attempts - 1).clamp(0, 10)).clamp(5, 3600)
        : attempts < 6
        ? 2 << (attempts - 1)
        : 60;
    final delayMs = backoffSeconds * 1000;
    nextAttemptMs = DateTime.now().millisecondsSinceEpoch + delayMs;
  }

  String diagnosticsSummary({int? nowMs}) {
    final dueInMs = nextAttemptMs <= 0
        ? 0
        : nextAttemptMs - (nowMs ?? DateTime.now().millisecondsSinceEpoch);
    if (isKeyDelivery) {
      return 'kind=group-key-control attempts=$attempts dueInMs=$dueInMs';
    }
    return 'id=$operationId kind=${kind.name} '
        'target=${targetId ?? groupId ?? ""} messageId=${messageId ?? ""} '
        'forcePlain=$forcePlain attempts=$attempts '
        'nextAttemptMs=$nextAttemptMs dueInMs=$dueInMs '
        'recipients=${recipients?.length ?? memberPeerIds?.length ?? 0}';
  }
}

class ReliablePendingOperationStore {
  final ApplicationStateBox? _stateBox;
  final String _stateKey;
  final void Function(String message) _log;
  final Map<String, ReliablePendingOperation> _operations =
      <String, ReliablePendingOperation>{};

  ReliablePendingOperationStore({
    required ApplicationStateBox? stateBox,
    required String stateKey,
    required void Function(String message) log,
  }) : _stateBox = stateBox,
       _stateKey = stateKey,
       _log = log;

  bool get isEmpty => _operations.isEmpty;

  bool contains(String operationId) => _operations.containsKey(operationId);
  bool isCurrent(ReliablePendingOperation operation) =>
      identical(_operations[operation.operationId], operation);

  RelayEnvelope? sealedEnvelope(String operationId) =>
      _operations[operationId]?.signedKeyEnvelope;

  Future<RelayEnvelope> seal(String operationId, RelayEnvelope envelope) async {
    final op = _operations[operationId];
    if (op == null) throw StateError('Outgoing operation unavailable');
    final box = _stateBox;
    if (box == null) return op.signedKeyEnvelope ??= envelope;
    late RelayEnvelope committed;
    await box.update(_stateKey, (rows) {
      if (rows is! List) throw StateError('Outgoing operation unavailable');
      final index = rows.indexWhere(
        (r) => r is Map && r['operationId'] == operationId,
      );
      if (index < 0) throw StateError('Outgoing operation unavailable');
      final row = Map<String, dynamic>.from(rows[index] as Map);
      final existing = row['signedKeyEnvelope'];
      committed = existing == null
          ? envelope
          : RelayEnvelope.fromJson(Map<String, dynamic>.from(existing as Map));
      row['signedKeyEnvelope'] = committed.toJson();
      return List<dynamic>.from(rows)..[index] = row;
    });
    op.signedKeyEnvelope = committed;
    return committed;
  }

  List<ReliablePendingOperation> snapshot() =>
      List<ReliablePendingOperation>.from(_operations.values);

  Future<void> restore() async {
    final box = _stateBox;
    if (box == null) {
      return;
    }
    final raw = box.get(_stateKey);
    if (raw is! List) {
      return;
    }
    for (final item in raw) {
      if (item is! Map) {
        continue;
      }
      final operation = ReliablePendingOperation.fromJson(
        Map<String, dynamic>.from(item),
      );
      if (operation == null) {
        continue;
      }
      _operations[operation.operationId] = operation;
    }
    if (_operations.isNotEmpty) {
      _log('pending:restored count=${_operations.length}');
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      for (final operation in _operations.values) {
        _log(
          'pending:restored item ${operation.diagnosticsSummary(nowMs: nowMs)}',
        );
      }
    }
  }

  Future<void> upsert(ReliablePendingOperation operation) async {
    _log('pending:upsert ${operation.diagnosticsSummary()}');
    final box = _stateBox;
    if (box != null) {
      await box.update(_stateKey, (raw) {
        final rows = List<dynamic>.from(raw as List? ?? []);
        final index = rows.indexWhere(
          (r) => r is Map && r['operationId'] == operation.operationId,
        );
        if (index < 0) {
          rows.add(operation.toJson());
        } else {
          final old = rows[index]['signedKeyEnvelope'];
          rows[index] = {...operation.toJson(), 'signedKeyEnvelope': ?old};
        }
        return rows;
      });
    }
    _operations[operation.operationId] = operation;
  }

  Future<void> remove(String operationId) async {
    final operation = _operations[operationId];
    if (operation == null) {
      return;
    }
    await _stateBox?.update(
      _stateKey,
      (raw) =>
          List<dynamic>.from(raw as List? ?? [])
            ..removeWhere((r) => r is Map && r['operationId'] == operationId),
    );
    if (isCurrent(operation)) _operations.remove(operationId);
  }

  Future<void> persist() async {
    final box = _stateBox;
    if (box == null) {
      return;
    }
    await box.update(_stateKey, (raw) {
      final rows = List<dynamic>.from(raw as List? ?? []);
      for (var i = 0; i < rows.length; i++) {
        final row = rows[i];
        final operation = row is Map ? _operations[row['operationId']] : null;
        if (operation != null) {
          rows[i] = {
            ...row as Map,
            'attempts': operation.attempts,
            'nextAttemptMs': operation.nextAttemptMs,
          };
        }
      }
      return rows;
    });
  }
}
