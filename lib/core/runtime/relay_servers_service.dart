// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'server_endpoint_normalizer.dart';

import '../node/node_capability_apis.dart';
import 'server_availability.dart';
import 'server_availability_poller.dart';
import 'server_availability_provider.dart';
import 'server_runtime_utils.dart';
import 'server_health_probe_worker.dart';
import 'storage_service.dart';

class RelayServersService implements ServerAvailabilityProvider {
  static const _storageKey = 'relay_servers';
  static const _healthyProbeInterval = Duration(seconds: 8);
  static const _defaultProbeTimeout = Duration(seconds: 4);

  final NetworkApi facade;
  final StorageService storage;
  final Duration _probeTimeout;
  late final ServerAvailabilityPoller _poller;

  final List<String> endpoints = <String>[];
  final _retention = <String, ({DateTime until, bool? supported})>{};
  bool? supportsLongRetention(String endpoint) {
    final entry = _retention[normalizeEndpoint(endpoint)];
    return entry != null && entry.until.isAfter(DateTime.now())
        ? entry.supported
        : null;
  }

  bool _disposed = false;

  RelayServersService({
    required this.facade,
    required this.storage,
    Duration probeTimeout = _defaultProbeTimeout,
  }) : _probeTimeout = probeTimeout {
    _poller = ServerAvailabilityPoller(
      providerKey: providerKey,
      serverKeysProvider: () => endpoints,
      probe: _probeEndpoint,
      seedAvailability: _initialAvailabilityForEndpoint,
      healthyProbeInterval: _healthyProbeInterval,
    );
  }

  ApplicationStateBox get _settings => storage.getSettings();

  @override
  String get providerKey => 'relay';

  @override
  List<String> get serverKeys => List<String>.unmodifiable(endpoints);

  /// Restores durable configuration without probes or runtime operations.
  void restoreLocal() {
    endpoints
      ..clear()
      ..addAll(_load());
  }

  @override
  Future<void> initialize() async {
    restoreLocal();
    _poller.syncKeys();
    await _persist();
    await facade.configureRelayServers(endpoints);
    _poller.start();
    unawaited(refreshAvailability());
  }

  Future<void> add(String endpoint) async {
    final normalized = normalizeEndpoint(endpoint);
    if (normalized.isEmpty || endpoints.contains(normalized)) {
      return;
    }
    endpoints.add(normalized);
    _poller.syncKeys();
    await _persist();
    await facade.addRelayServer(normalized);
    unawaited(refreshAvailability());
  }

  Future<void> remove(String endpoint) async {
    final normalized = normalizeEndpoint(endpoint);
    endpoints.remove(normalized);
    _retention.remove(normalized);
    _poller.syncKeys();
    await _persist();
    await facade.removeRelayServer(normalized);
  }

  Future<void> replace(List<String> next) async {
    endpoints
      ..clear()
      ..addAll(ServerRuntimeUtils.uniqueNormalized(next, normalizeEndpoint));
    _retention.removeWhere((endpoint, _) => !endpoints.contains(endpoint));
    _poller.syncKeys();
    await _persist();
    await facade.configureRelayServers(endpoints);
    unawaited(refreshAvailability());
  }

  Future<void> merge(List<String> incoming) async {
    ServerRuntimeUtils.mergeUnique(endpoints, incoming, normalizeEndpoint);
    _poller.syncKeys();
    await _persist();
    await facade.configureRelayServers(endpoints);
    unawaited(refreshAvailability());
  }

  Future<void> putFirst(String endpoint) async {
    final normalized = normalizeEndpoint(endpoint);
    final changed = ServerRuntimeUtils.putFirst(endpoints, normalized);
    if (!changed) {
      return;
    }
    _poller.syncKeys();
    await _persist();
    await facade.configureRelayServers(endpoints);
    unawaited(refreshAvailability());
  }

  @override
  Stream<Map<String, ServerAvailability>> get availabilityStream =>
      _poller.availabilityStream;

  @override
  Map<String, ServerAvailability> get availabilitySnapshot =>
      _poller.availabilitySnapshot;

  @override
  ServerAvailability availabilityFor(String endpoint) =>
      _poller.availabilityFor(endpoint);

  @override
  Future<void> refreshAvailability() async {
    if (_disposed) {
      return;
    }
    await _poller.refreshAvailability();
  }

  void pauseProbing() => _poller.pause();

  void resumeProbing() => _poller.resume();

  Future<void> refreshAvailabilityFor(
    List<String> selectedEndpoints, {
    bool force = false,
  }) async {
    if (_disposed) {
      return;
    }
    await _poller.refreshAvailabilityFor(selectedEndpoints, force: force);
  }

  @override
  void dispose() {
    _disposed = true;
    _poller.dispose();
  }

  List<String> _load() {
    final raw = _settings.get(_storageKey);
    if (raw is List) {
      final values = raw.whereType<String>();
      return ServerRuntimeUtils.uniqueNormalized(values, normalizeEndpoint);
    }
    return ServerRuntimeUtils.uniqueNormalized(
      List<String>.from(facade.relayServers),
      normalizeEndpoint,
    );
  }

  static String normalizeEndpoint(String input) =>
      ServerEndpointNormalizer.normalizeRelay(input);

  Future<void> _persist() async {
    await _settings.put(_storageKey, List<String>.from(endpoints));
  }

  Future<ServerAvailability> _probeEndpoint(String endpoint) async {
    final trimmed = endpoint.trim();
    if (trimmed.isEmpty) {
      return const ServerAvailability.unknown();
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) {
      return ServerAvailability.unavailable(
        error: 'некорректный адрес',
        checkedAt: DateTime.now(),
      );
    }

    final refresh = _retention[trimmed]?.until.isAfter(DateTime.now()) != true;
    final result = await runServerHealthProbeInWorker(
      kind: ServerHealthProbeKind.relay,
      readCapabilities: refresh,
      endpoint: trimmed,
      timeout: _probeTimeout,
    );
    if (refresh && !_disposed && endpoints.contains(trimmed)) {
      _retention[trimmed] = (
        until: DateTime.now().add(const Duration(minutes: 15)),
        supported: result.longRetention,
      );
    }
    return result.available
        ? ServerAvailability.available(checkedAt: DateTime.now())
        : ServerAvailability.unavailable(
            error: result.error ?? 'relay probe failed',
            checkedAt: DateTime.now(),
          );
  }

  ServerAvailability _initialAvailabilityForEndpoint(String endpoint) {
    final normalized = normalizeEndpoint(endpoint);
    if (normalized.isEmpty) {
      return const ServerAvailability.unknown();
    }
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.trim().isEmpty) {
      return ServerAvailability.unavailable(
        error: 'некорректный адрес',
        checkedAt: DateTime.now(),
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        !_isSafeRelayHost(uri.host.trim())) {
      return ServerAvailability.unavailable(
        error: 'некорректный адрес',
        checkedAt: DateTime.now(),
      );
    }
    return const ServerAvailability.unknown();
  }

  bool _isSafeRelayHost(String host) {
    return ServerRuntimeUtils.isSafeHost(host);
  }
}
