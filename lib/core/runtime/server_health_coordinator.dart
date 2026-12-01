// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';

import '../node/node_capability_apis.dart';
import '../relay/relay_models.dart';
import '../turn/turn_server_config.dart';
import 'app_file_logger.dart';
import 'bootstrap_servers_service.dart';
import 'initial_server_config_bootstrapper.dart';
import 'infrastructure_routing_service.dart';
import 'main_isolate_stall_diagnostics.dart';
import 'relay_servers_service.dart';
import 'push_servers_service.dart';
import 'server_availability.dart';
import 'server_availability_provider.dart';
import 'server_availability_service.dart';
import 'storage_service.dart';
import 'structured_diagnostic.dart';
import 'turn_servers_service.dart';

/// Shared runtime coordinator for server-health providers.
///
/// It owns a single set of bootstrap/relay/turn availability services and
/// exposes them to both runtime bootstrap and UI, so the app does not create
/// duplicate probe loops for the same configured server lists.
class ServerHealthCoordinator with WidgetsBindingObserver {
  static const _availabilityStorageKey = 'server_availability.v1';
  static const _availabilityMaxAge = Duration(minutes: 15);
  // Transitional composition seam. The runtime graph creates this coordinator
  // before UI composition; callers currently reach it through capability APIs.
  // INFRA-ROUTING-009 will remove this compatibility lookup after all call
  // sites receive the composed instance directly.
  static ServerHealthCoordinator? _instance;
  final NetworkApi facade;
  final StorageService storage;

  late final BootstrapServersService bootstrap;
  late final RelayServersService relay;
  late final TurnServersService turn;
  late final PushServersService push;
  late final ServerAvailabilityService availability;
  late final InfrastructureRoutingService routing;

  Future<void>? _initializeFuture;
  final Connectivity _connectivity = Connectivity();
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  List<ConnectivityResult> _lastConnectivity = const <ConnectivityResult>[];
  Future<void>? _refreshFuture;
  Timer? _recoveryTimer;
  final List<StreamSubscription<dynamic>> _availabilitySubscriptions = [];
  final List<_RelayWriteDiagnostic> _recentRelayWrites = [];
  bool _disposed = false;
  bool _foreground = true;

  factory ServerHealthCoordinator({
    required NetworkApi facade,
    required StorageService storage,
  }) {
    return _instance ??= ServerHealthCoordinator._(
      facade: facade,
      storage: storage,
    );
  }

  ServerHealthCoordinator._({required this.facade, required this.storage}) {
    bootstrap = BootstrapServersService(facade: facade, storage: storage);
    relay = RelayServersService(facade: facade, storage: storage);
    turn = TurnServersService(facade: facade, storage: storage);
    push = PushServersService(storage: storage);
    availability = ServerAvailabilityService();
    routing = InfrastructureRoutingService(availability: availability);
  }

  void restoreLocalConfiguration() {
    bootstrap.restoreLocal();
    relay.restoreLocal();
    turn.restoreLocal();
    push.restoreLocal();
  }

  Future<void> initialize() {
    final inFlight = _initializeFuture;
    if (inFlight != null) {
      return inFlight;
    }
    _initializeFuture = _initializeImpl();
    return _initializeFuture!;
  }

  Future<void> _initializeImpl() async {
    await bootstrap.initialize();
    await relay.initialize();
    await turn.initialize();
    await push.initialize();
    await InitialServerConfigBootstrapper(
      bootstrap: bootstrap,
      relay: relay,
      turn: turn,
      push: push,
    ).importIfEmpty();
    _bindAvailabilityProducers();
    _restoreAvailability();
    _availabilitySubscriptions.add(
      availability.changes.listen((_) => unawaited(_persistAvailability())),
    );
    WidgetsBinding.instance.addObserver(this);
    _foreground = _isForegroundLifecycle(
      WidgetsBinding.instance.lifecycleState,
    );
    if (!_foreground) {
      _pauseProbing();
    }
    await _startConnectivityWatch();
    _scheduleRecovery('startup');
  }

  /// Ensures initial defaults for an invite without changing startup's
  /// best-effort failure policy.
  Future<void> ensureInitialServerConfigForInvite() async {
    await InitialServerConfigBootstrapper(
      bootstrap: bootstrap,
      relay: relay,
      turn: turn,
      push: push,
    ).importIfEmpty(throwOnFailure: true);
  }

  Future<void> refreshAll() async {
    if (_disposed || !_foreground) {
      return;
    }
    final inFlight = _refreshFuture;
    if (inFlight != null) {
      return inFlight;
    }
    _refreshFuture = _refreshAllImpl();
    try {
      await _refreshFuture;
    } finally {
      _refreshFuture = null;
    }
  }

  Future<void> refreshRelayEndpoints(List<String> endpoints) async {
    if (_disposed) {
      return;
    }
    await relay.refreshAvailabilityFor(endpoints, force: true);
  }

  Future<void> refreshTurnUrls(List<String> urls) async {
    if (_disposed) {
      return;
    }
    await turn.refreshAvailabilityFor(urls);
  }

  List<String> get bootstrapEndpoints => bootstrap.endpoints;
  List<String> get relayEndpoints => relay.endpoints;
  List<TurnServerConfig> get turnServers => turn.servers;
  List<String> get pushEndpoints => push.endpoints;

  Stream<Map<String, ServerAvailability>> get bootstrapAvailabilityStream =>
      bootstrap.availabilityStream;
  Stream<Map<String, ServerAvailability>> get relayAvailabilityStream =>
      relay.availabilityStream;
  Stream<Map<String, ServerAvailability>> get turnAvailabilityStream =>
      turn.availabilityStream;
  Stream<Map<String, ServerAvailability>> get pushAvailabilityStream =>
      push.availabilityStream;
  Map<String, ServerAvailability> get bootstrapAvailabilitySnapshot =>
      bootstrap.availabilitySnapshot;
  Map<String, ServerAvailability> get relayAvailabilitySnapshot =>
      relay.availabilitySnapshot;
  Map<String, ServerAvailability> get turnAvailabilitySnapshot =>
      turn.availabilitySnapshot;
  Map<String, ServerAvailability> get pushAvailabilitySnapshot =>
      push.availabilitySnapshot;

  ServerAvailability bootstrapAvailabilityFor(String endpoint) =>
      bootstrap.availabilityFor(endpoint);
  ServerAvailability relayAvailabilityFor(String endpoint) =>
      relay.availabilityFor(endpoint);
  ServerAvailability turnAvailabilityFor(String url) =>
      turn.availabilityFor(url);
  ServerAvailability pushAvailabilityFor(String endpoint) =>
      push.availabilityFor(endpoint);

  /// Sanitized runtime diagnostic; it never includes payloads, credentials or
  /// device tokens.
  String diagnosticSnapshot() {
    final lines = <String>['[server-health]'];
    for (final record in availability.snapshot()) {
      final excluded = !record.enabled
          ? 'disabled'
          : record.isCircuitOpen
          ? 'circuit_open'
          : record.state == InfrastructureServerState.unhealthy
          ? 'unhealthy'
          : 'eligible';
      lines.add(
        'type=${record.serverType.name} endpoint=${_sanitizeEndpoint(record.endpoint)} '
        'configured=${record.configured} enabled=${record.enabled} '
        'state=${record.state.name} latencyMs=${record.lastLatencyMs ?? '-'} '
        'failures=${record.consecutiveFailures} '
        'reason=${record.lastFailureReason ?? '-'} '
        'circuitUntil=${record.circuitOpenUntil?.toIso8601String() ?? '-'} '
        'excluded=$excluded',
      );
    }
    lines.add('[routing]');
    for (final entry in availabilityRoutingPlans.entries) {
      final plan = entry.value;
      lines.add(
        'operation=${entry.key.name} candidates=${plan.candidates.length} '
        'selected=${plan.candidates.isEmpty ? '-' : _sanitizeEndpoint(plan.candidates.first.endpoint)}',
      );
    }
    lines.add('[relay-writes]');
    if (_recentRelayWrites.isEmpty) {
      lines.add('lastWrite=none');
    } else {
      for (final write in _recentRelayWrites) {
        lines.add(
          'completedAt=${write.completedAt.toIso8601String()} '
          'storedAt=${write.successfulRelayEndpoints.join(',')} '
          'quorumSatisfied=${write.quorumSatisfied}',
        );
      }
    }
    return lines.join('\n');
  }

  Map<InfrastructureOperation, InfrastructureRoutingPlan>
  get availabilityRoutingPlans => routing.lastPlans;

  /// Retains only the safe routing outcome needed to diagnose where a relay
  /// write was stored. Object IDs and message data intentionally are not kept.
  void recordRelayWrite(RelayWriteReceipt receipt) {
    _recentRelayWrites.add(
      _RelayWriteDiagnostic(
        completedAt: receipt.completedAt,
        successfulRelayEndpoints: receipt.successfulRelayIds
            .map(_sanitizeEndpoint)
            .toList(growable: false),
        quorumSatisfied: receipt.quorumSatisfied,
      ),
    );
    if (_recentRelayWrites.length > 16) {
      _recentRelayWrites.removeRange(0, _recentRelayWrites.length - 16);
    }
  }

  Future<void> _refreshAllImpl() async {
    if (_disposed) {
      return;
    }
    await MainIsolateStallDiagnostics.measure(
      'server_health_refresh',
      () async {
        await Future.wait([
          _refreshProvider(
            DiagnosticCheckpoint.bootstrapHealthProbe,
            bootstrap,
          ),
          _refreshProvider(DiagnosticCheckpoint.relayHealthProbe, relay),
          _refreshProvider(DiagnosticCheckpoint.turnHealthProbe, turn),
          _refreshProvider(DiagnosticCheckpoint.pushHealthRefresh, push),
        ]);
      },
    );
  }

  Future<void> _startConnectivityWatch() async {
    try {
      _lastConnectivity = await _connectivity.checkConnectivity();
    } catch (_) {
      _lastConnectivity = const <ConnectivityResult>[];
    }
    await _connectivitySubscription?.cancel();
    _connectivitySubscription = _connectivity.onConnectivityChanged.listen((
      results,
    ) {
      if (_sameConnectivity(_lastConnectivity, results)) {
        return;
      }
      final previous = List<ConnectivityResult>.from(_lastConnectivity);
      _lastConnectivity = List<ConnectivityResult>.from(results);
      _log(
        'connectivity changed from=$previous to=$results recovery=scheduled',
      );
      if (_hasNetworkConnectivity(results)) {
        _scheduleRecovery('connectivity');
      }
    });
  }

  bool _hasNetworkConnectivity(List<ConnectivityResult> results) {
    return results.any(
      (result) =>
          result == ConnectivityResult.mobile ||
          result == ConnectivityResult.wifi ||
          result == ConnectivityResult.ethernet ||
          result == ConnectivityResult.vpn ||
          result == ConnectivityResult.other,
    );
  }

  static String _sanitizeEndpoint(String endpoint) {
    final withoutCredentials = endpoint.trim().replaceFirst(
      RegExp(r'(://)[^/@\s]+@'),
      r'$1',
    );
    final withoutQuery = withoutCredentials.split(RegExp(r'[?#]')).first;
    return withoutQuery.length <= 160
        ? withoutQuery
        : withoutQuery.substring(0, 160);
  }

  bool _sameConnectivity(
    List<ConnectivityResult> a,
    List<ConnectivityResult> b,
  ) {
    if (a.length != b.length) {
      return false;
    }
    final aSorted = List<ConnectivityResult>.from(a)
      ..sort((left, right) => left.index.compareTo(right.index));
    final bSorted = List<ConnectivityResult>.from(b)
      ..sort((left, right) => left.index.compareTo(right.index));
    for (var i = 0; i < aSorted.length; i++) {
      if (aSorted[i] != bSorted[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      _resumeProbing();
      _log('app resumed recovery=scheduled');
      _scheduleRecovery('resume');
      return;
    }
    _foreground = false;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _pauseProbing();
    _log('app lifecycle=$state probing=paused');
  }

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    if (identical(_instance, this)) {
      _instance = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    await _connectivitySubscription?.cancel();
    for (final subscription in _availabilitySubscriptions) {
      await subscription.cancel();
    }
    _availabilitySubscriptions.clear();
    bootstrap.dispose();
    relay.dispose();
    turn.dispose();
    push.dispose();
    availability.dispose();
  }

  void _bindAvailabilityProducers() {
    _syncProviderAvailability(
      type: InfrastructureServerType.bootstrap,
      configured: bootstrap.endpoints,
      enabled: bootstrap.endpoints,
      snapshot: bootstrap.availabilitySnapshot,
      source: 'bootstrap_probe',
    );
    _syncProviderAvailability(
      type: InfrastructureServerType.relay,
      configured: relay.endpoints,
      enabled: relay.endpoints,
      snapshot: relay.availabilitySnapshot,
      source: 'relay_probe',
    );
    _syncProviderAvailability(
      type: InfrastructureServerType.turn,
      configured: turn.servers.map((server) => server.url),
      enabled: turn.servers.map((server) => server.url),
      snapshot: turn.availabilitySnapshot,
      source: 'turn_probe',
    );
    _syncProviderAvailability(
      type: InfrastructureServerType.push,
      configured: push.endpoints,
      enabled: push.activeEndpoints,
      snapshot: push.availabilitySnapshot,
      source: 'push_probe',
    );
    _availabilitySubscriptions.addAll([
      bootstrap.availabilityStream.listen(
        (snapshot) => _syncProviderAvailability(
          type: InfrastructureServerType.bootstrap,
          configured: bootstrap.endpoints,
          enabled: bootstrap.endpoints,
          snapshot: snapshot,
          source: 'bootstrap_probe',
        ),
      ),
      relay.availabilityStream.listen(
        (snapshot) => _syncProviderAvailability(
          type: InfrastructureServerType.relay,
          configured: relay.endpoints,
          enabled: relay.endpoints,
          snapshot: snapshot,
          source: 'relay_probe',
        ),
      ),
      turn.availabilityStream.listen(
        (snapshot) => _syncProviderAvailability(
          type: InfrastructureServerType.turn,
          configured: turn.servers.map((server) => server.url),
          enabled: turn.servers.map((server) => server.url),
          snapshot: snapshot,
          source: 'turn_probe',
        ),
      ),
      push.availabilityStream.listen(
        (snapshot) => _syncProviderAvailability(
          type: InfrastructureServerType.push,
          configured: push.endpoints,
          enabled: push.activeEndpoints,
          snapshot: snapshot,
          source: 'push_probe',
        ),
      ),
    ]);
  }

  void _syncProviderAvailability({
    required InfrastructureServerType type,
    required Iterable<String> configured,
    required Iterable<String> enabled,
    required Map<String, ServerAvailability> snapshot,
    required String source,
  }) {
    availability.reconcileConfigured(
      serverType: type,
      configuredEndpoints: configured,
      enabledEndpoints: enabled,
      source: source,
    );
    for (final entry in snapshot.entries) {
      if (entry.value.isAvailable == null) continue;
      availability.observe(
        serverType: type,
        endpoint: entry.key,
        availability: entry.value,
        source: source,
      );
    }
  }

  void _restoreAvailability() {
    final raw = storage.getSettings().get(_availabilityStorageKey);
    if (raw is! List) return;
    availability.restorePersisted(
      raw.whereType<Map>().map((entry) => Map<String, dynamic>.from(entry)),
      maxAge: _availabilityMaxAge,
    );
  }

  Future<void> _persistAvailability() async {
    try {
      await storage.getSettings().put(
        _availabilityStorageKey,
        availability.exportPersisted(),
      );
    } catch (error) {
      _log('availability persistence failed error=$error');
    }
  }

  void _log(String message) {
    AppFileLogger.log('[server_health] $message');
  }

  Future<void> _refreshProvider(
    DiagnosticCheckpoint checkpoint,
    ServerAvailabilityProvider provider,
  ) async {
    try {
      await AppFileLogger.newContext.trace(
        DiagnosticEventCode.serverHealthRefresh,
        DiagnosticComponent.runtime,
        DiagnosticStage.operation,
        provider.refreshAvailability,
        checkpoint: checkpoint,
      );
    } catch (_) {
      // The provider trace records the typed failure. Other providers keep running.
    }
  }

  void _scheduleRecovery(String reason) {
    if (_disposed || !_foreground) {
      _log('recovery skip reason=$reason foreground=$_foreground');
      return;
    }
    if (_recoveryTimer != null) {
      _log('recovery join reason=$reason');
      return;
    }
    _log('recovery scheduled reason=$reason');
    _recoveryTimer = Timer(const Duration(milliseconds: 750), () {
      _recoveryTimer = null;
      unawaited(_runRecovery(reason));
    });
  }

  Future<void> _runRecovery(String reason) async {
    if (_disposed || !_foreground) {
      return;
    }
    _log('recovery start reason=$reason');
    await MainIsolateStallDiagnostics.measure(
      'connectivity_recovery',
      refreshAll,
    );
    if (_disposed || !_foreground) {
      return;
    }
    try {
      await facade.syncPushDeviceState(
        reason: reason == 'startup' ? 'startup' : 'resume_or_connectivity',
        forceRegister: true,
        forcePolicy: true,
      );
      if (reason == 'connectivity') {
        await facade.retryPendingPushDeviceStateSync(reason: 'connectivity');
      }
    } catch (error) {
      _log('recovery push-state failed reason=$reason error=$error');
    }
  }

  void _pauseProbing() {
    bootstrap.pauseProbing();
    relay.pauseProbing();
    turn.pauseProbing();
    push.pauseProbing();
  }

  void _resumeProbing() {
    bootstrap.resumeProbing();
    relay.resumeProbing();
    turn.resumeProbing();
    push.resumeProbing();
  }

  bool _isForegroundLifecycle(AppLifecycleState? state) {
    return state == null || state == AppLifecycleState.resumed;
  }
}

class _RelayWriteDiagnostic {
  const _RelayWriteDiagnostic({
    required this.completedAt,
    required this.successfulRelayEndpoints,
    required this.quorumSatisfied,
  });

  final DateTime completedAt;
  final List<String> successfulRelayEndpoints;
  final bool quorumSatisfied;
}
