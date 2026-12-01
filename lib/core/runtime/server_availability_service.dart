// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'server_availability.dart';

enum InfrastructureServerType { bootstrap, relay, push, turn }

enum InfrastructureServerState {
  unknown,
  healthy,
  degraded,
  unhealthy,
  disabled,
}

/// Immutable canonical runtime state for one configured infrastructure endpoint.
class InfrastructureServerAvailability {
  const InfrastructureServerAvailability({
    required this.serverId,
    required this.serverType,
    required this.endpoint,
    required this.configured,
    required this.enabled,
    required this.state,
    this.lastSuccessAt,
    this.lastFailureAt,
    this.consecutiveFailures = 0,
    this.lastLatencyMs,
    this.lastFailureReason,
    this.circuitOpenUntil,
    this.lastProbeAt,
    this.source,
    this.version,
  });

  final String serverId;
  final InfrastructureServerType serverType;
  final String endpoint;
  final bool configured;
  final bool enabled;
  final InfrastructureServerState state;
  final DateTime? lastSuccessAt;
  final DateTime? lastFailureAt;
  final int consecutiveFailures;
  final int? lastLatencyMs;
  final String? lastFailureReason;
  final DateTime? circuitOpenUntil;
  final DateTime? lastProbeAt;
  final String? source;
  final String? version;

  bool get isCircuitOpen =>
      circuitOpenUntil != null && circuitOpenUntil!.isAfter(DateTime.now());

  InfrastructureServerAvailability copyWith({
    bool? configured,
    bool? enabled,
    InfrastructureServerState? state,
    DateTime? lastSuccessAt,
    DateTime? lastFailureAt,
    int? consecutiveFailures,
    int? lastLatencyMs,
    String? lastFailureReason,
    bool clearLastFailureReason = false,
    DateTime? circuitOpenUntil,
    bool clearCircuitOpenUntil = false,
    DateTime? lastProbeAt,
    String? source,
    String? version,
  }) => InfrastructureServerAvailability(
    serverId: serverId,
    serverType: serverType,
    endpoint: endpoint,
    configured: configured ?? this.configured,
    enabled: enabled ?? this.enabled,
    state: state ?? this.state,
    lastSuccessAt: lastSuccessAt ?? this.lastSuccessAt,
    lastFailureAt: lastFailureAt ?? this.lastFailureAt,
    consecutiveFailures: consecutiveFailures ?? this.consecutiveFailures,
    lastLatencyMs: lastLatencyMs ?? this.lastLatencyMs,
    lastFailureReason: clearLastFailureReason
        ? null
        : lastFailureReason ?? this.lastFailureReason,
    circuitOpenUntil: clearCircuitOpenUntil
        ? null
        : circuitOpenUntil ?? this.circuitOpenUntil,
    lastProbeAt: lastProbeAt ?? this.lastProbeAt,
    source: source ?? this.source,
    version: version ?? this.version,
  );
}

/// Single runtime truth source for availability of Bootstrap, Relay, Push and
/// TURN endpoints. Protocol-specific services only produce observations.
class ServerAvailabilityService {
  ServerAvailabilityService({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, InfrastructureServerAvailability> _records = {};
  final _changes =
      StreamController<List<InfrastructureServerAvailability>>.broadcast();

  Stream<List<InfrastructureServerAvailability>> get changes => _changes.stream;

  List<InfrastructureServerAvailability> snapshot({
    InfrastructureServerType? serverType,
  }) => List<InfrastructureServerAvailability>.unmodifiable(
    _records.values.where(
      (record) => serverType == null || record.serverType == serverType,
    ),
  );

  InfrastructureServerAvailability? lookup(
    InfrastructureServerType type,
    String endpoint,
  ) => _records[_key(type, endpoint.trim())];

  /// Reconciles configured endpoints. Disabled endpoints remain visible in the
  /// snapshot but are never eligible as candidates.
  void reconcileConfigured({
    required InfrastructureServerType serverType,
    required Iterable<String> configuredEndpoints,
    Iterable<String>? enabledEndpoints,
    String? source,
    String? version,
  }) {
    final configured = configuredEndpoints
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet();
    final enabled = (enabledEndpoints ?? configured)
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet();
    _records.removeWhere(
      (key, record) =>
          record.serverType == serverType &&
          !configured.contains(record.endpoint),
    );
    for (final endpoint in configured) {
      final key = _key(serverType, endpoint);
      final isEnabled = enabled.contains(endpoint);
      final previous = _records[key];
      _records[key] = previous == null
          ? InfrastructureServerAvailability(
              serverId: key,
              serverType: serverType,
              endpoint: endpoint,
              configured: true,
              enabled: isEnabled,
              state: isEnabled
                  ? InfrastructureServerState.unknown
                  : InfrastructureServerState.disabled,
              source: source,
              version: version,
            )
          : previous.copyWith(
              configured: true,
              enabled: isEnabled,
              state: isEnabled
                  ? (previous.state == InfrastructureServerState.disabled
                        ? InfrastructureServerState.unknown
                        : previous.state)
                  : InfrastructureServerState.disabled,
              source: source,
              version: version,
            );
    }
    _emit();
  }

  /// Records either a probe or a real protocol operation observation.
  void observe({
    required InfrastructureServerType serverType,
    required String endpoint,
    required ServerAvailability availability,
    required String source,
    int? latencyMs,
    String? version,
  }) {
    final record = lookup(serverType, endpoint);
    if (record == null || !record.configured || !record.enabled) return;
    // Each provider snapshot can include checks already applied from prior
    // endpoint updates. Count each timestamped observation only once.
    final reportedAt = availability.checkedAt;
    if (reportedAt != null &&
        record.lastProbeAt?.isBefore(reportedAt) == false) {
      return;
    }
    final now = _clock();
    final checkedAt = reportedAt ?? now;
    if (availability.isAvailable == true) {
      _records[record.serverId] = record.copyWith(
        state: InfrastructureServerState.healthy,
        lastSuccessAt: checkedAt,
        consecutiveFailures: 0,
        lastLatencyMs: latencyMs,
        clearLastFailureReason: true,
        clearCircuitOpenUntil: true,
        lastProbeAt: checkedAt,
        source: source,
        version: version,
      );
    } else if (availability.isAvailable == false) {
      final failures = record.consecutiveFailures + 1;
      _records[record.serverId] = record.copyWith(
        state: failures == 1
            ? InfrastructureServerState.degraded
            : InfrastructureServerState.unhealthy,
        lastFailureAt: checkedAt,
        consecutiveFailures: failures,
        lastLatencyMs: latencyMs,
        lastFailureReason: _sanitizeFailureReason(availability.error),
        lastProbeAt: checkedAt,
        source: source,
        version: version,
      );
    } else {
      _records[record.serverId] = record.copyWith(
        state: InfrastructureServerState.unknown,
        lastProbeAt: checkedAt,
        source: source,
        version: version,
      );
    }
    _emit();
  }

  /// Returns enabled healthy/degraded endpoints first. Unhealthy endpoints are
  /// available only as a last resort, so a known-dead endpoint cannot delay a
  /// healthy candidate.
  List<InfrastructureServerAvailability> candidates(
    InfrastructureServerType type,
  ) {
    final records = snapshot(
      serverType: type,
    ).where((record) => record.configured && record.enabled).toList();
    final preferred = records
        .where(
          (record) =>
              !record.isCircuitOpen &&
              (record.state == InfrastructureServerState.healthy ||
                  record.state == InfrastructureServerState.degraded),
        )
        .toList();
    if (preferred.isNotEmpty) return preferred;
    return records.where((record) => !record.isCircuitOpen).toList();
  }

  List<Map<String, dynamic>> exportPersisted({int limit = 64}) => snapshot()
      .where((record) => record.state != InfrastructureServerState.unknown)
      .take(limit)
      .map(
        (record) => <String, dynamic>{
          'type': record.serverType.name,
          'endpoint': record.endpoint,
          'state': record.state.name,
          'lastSuccessAt': record.lastSuccessAt?.toIso8601String(),
          'lastFailureAt': record.lastFailureAt?.toIso8601String(),
          'failures': record.consecutiveFailures,
          'lastProbeAt': record.lastProbeAt?.toIso8601String(),
        },
      )
      .toList(growable: false);

  void restorePersisted(
    Iterable<Map<String, dynamic>> entries, {
    required Duration maxAge,
  }) {
    final now = _clock();
    for (final entry in entries) {
      final type = InfrastructureServerType.values
          .where((value) => value.name == entry['type'])
          .firstOrNull;
      final endpoint = entry['endpoint']?.toString().trim() ?? '';
      final checkedAt = DateTime.tryParse(
        entry['lastProbeAt']?.toString() ?? '',
      )?.toLocal();
      if (type == null ||
          endpoint.isEmpty ||
          checkedAt == null ||
          now.difference(checkedAt) > maxAge) {
        continue;
      }
      final record = lookup(type, endpoint);
      if (record == null) {
        continue;
      }
      final state = InfrastructureServerState.values
          .where((value) => value.name == entry['state'])
          .firstOrNull;
      if (state == null || state == InfrastructureServerState.disabled) {
        continue;
      }
      _records[record.serverId] = record.copyWith(
        state: state,
        lastSuccessAt: DateTime.tryParse(
          entry['lastSuccessAt']?.toString() ?? '',
        ),
        lastFailureAt: DateTime.tryParse(
          entry['lastFailureAt']?.toString() ?? '',
        ),
        consecutiveFailures: entry['failures'] is int
            ? entry['failures'] as int
            : 0,
        lastProbeAt: checkedAt,
        source: 'persisted_probation',
      );
    }
    _emit();
  }

  void dispose() => _changes.close();

  String? _sanitizeFailureReason(String? value) {
    if (value == null) return null;
    final normalized = value
        .replaceAll(RegExp(r'https?://[^\s]+'), '<endpoint>')
        .replaceAll(
          RegExp(
            r'(token|authorization|bearer|password)=?[^\s,;]+',
            caseSensitive: false,
          ),
          r'$1=<redacted>',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (normalized.isEmpty) return null;
    return normalized.length <= 120 ? normalized : normalized.substring(0, 120);
  }

  String _key(InfrastructureServerType type, String endpoint) =>
      '${type.name}:$endpoint';
  void _emit() {
    if (!_changes.isClosed) _changes.add(snapshot());
  }
}
