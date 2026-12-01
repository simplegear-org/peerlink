// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';

import 'turn_server_config.dart';
import 'turn_node.dart';
import 'turn_credentials.dart';
import '../runtime/server_availability.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

class TurnAllocator {
  static const Duration _sharedHealthFreshness = Duration(seconds: 20);
  static const int _refreshShortlistSize = 3;
  final List<TurnNode> _nodes = [];
  ServerAvailability? Function(String url)? _availabilityLookup;
  Future<void> Function(List<String> urls)? _availabilityRefresh;
  List<String> Function()? _routingCandidates;

  TurnNode? _active;
  Timer? _healthTimer;

  bool _initialized = false;

  // Callbacks для обратной связи с TurnServersService
  void Function(String url)? _onSuccess;
  void Function(String url)? _onFailure;

  // ================================
  // PUBLIC API
  // ================================

  void setCallbacks({
    void Function(String url)? onSuccess,
    void Function(String url)? onFailure,
  }) {
    _onSuccess = onSuccess;
    _onFailure = onFailure;
  }

  void setAvailabilityLookup(
    ServerAvailability? Function(String url)? availabilityLookup,
  ) {
    _availabilityLookup = availabilityLookup;
    _recalculateActive();
  }

  void setAvailabilityRefresh(
    Future<void> Function(List<String> urls)? availabilityRefresh,
  ) {
    _availabilityRefresh = availabilityRefresh;
  }

  void setRoutingCandidates(List<String> Function()? candidates) {
    _routingCandidates = candidates;
    _recalculateActive();
  }

  Future<void> initialize() async {
    if (_initialized) return;

    _startHealthMonitoring();

    _initialized = true;
  }

  void dispose() {
    _healthTimer?.cancel();
  }

  void registerServer({
    required String url,
    required String username,
    required String password,
    int priority = 100,
  }) {
    final existing = _findNode(url);
    if (existing != null) {
      _nodes.remove(existing);
    }

    _nodes.add(
      TurnNode(
        credentials: TurnCredentials(
          url: url,
          username: username,
          password: password,
        ),
        priority: priority,
      ),
    );

    _recalculateActive();
  }

  void configureServers(List<TurnServerConfig> servers) {
    final validServers = <TurnServerConfig>[];
    for (final server in servers) {
      final url = server.url.trim();
      if (url.isEmpty) {
        continue;
      }
      if (!_isSafeTurnUrl(url)) {
        _log('configure:skip invalid url=$url');
        continue;
      }
      validServers.add(server.copyWith(url: url));
    }
    _nodes
      ..clear()
      ..addAll(
        validServers.map(
          (server) => TurnNode(
            credentials: TurnCredentials(
              url: server.url,
              username: server.username,
              password: server.password,
            ),
            priority: server.priority,
          ),
        ),
      );
    _log(
      'configure count=${_nodes.length} urls=${_nodes.map((n) => n.credentials.url).join(',')}',
    );
    _recalculateActive();
  }

  bool _isSafeTurnUrl(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null) {
      return false;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'turn' && scheme != 'turns') {
      return false;
    }
    final host = uri.host.isNotEmpty
        ? uri.host.trim()
        : uri.path.split(':').first.trim();
    if (host.isEmpty || host.contains('%')) {
      return false;
    }
    try {
      if (InternetAddress.tryParse(host) != null) {
        return true;
      }
    } on FormatException {
      return false;
    }
    final domainPattern = RegExp(r'^[A-Za-z0-9.-]+$');
    return domainPattern.hasMatch(host);
  }

  TurnCredentials? allocate() {
    if (_active == null) {
      _recalculateActive();
    }

    if (_active == null || _effectiveHealthy(_active!) != true) {
      AppFileLogger.context.event(
        DiagnosticEventCode.turnSelection,
        DiagnosticComponent.calls,
        DiagnosticStage.ice,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.turnUnavailable,
        retryable: true,
      );
      _log('allocate active=null-or-unhealthy');
      return null;
    }

    _log('allocate active=${_active!.credentials.url}');
    return _active!.credentials;
  }

  List<TurnCredentials> allocateAll() {
    if (_active == null) {
      _recalculateActive();
    }
    if (_nodes.isEmpty) {
      AppFileLogger.context.event(
        DiagnosticEventCode.turnSelection,
        DiagnosticComponent.calls,
        DiagnosticStage.ice,
        DiagnosticResult.failed,
        reason: DiagnosticReason.turnUnavailable,
        candidates: 0,
      );
      _log('allocateAll empty');
      return const <TurnCredentials>[];
    }

    final ordered = _orderedNodes();
    final healthy = ordered
        .where((node) => _effectiveHealthy(node) == true)
        .toList(growable: false);
    final source = healthy.isNotEmpty ? healthy : ordered;
    AppFileLogger.context.event(
      DiagnosticEventCode.turnSelection,
      DiagnosticComponent.calls,
      DiagnosticStage.ice,
      DiagnosticResult.success,
      candidates: source.length,
    );
    _log(
      'allocateAll count=${source.length} urls=${source.map((n) => n.credentials.url).join(',')}',
    );
    return source.map((node) => node.credentials).toList(growable: false);
  }

  Future<void> refreshSelectionIfNeeded({
    int limit = _refreshShortlistSize,
  }) async {
    final refresh = _availabilityRefresh;
    if (refresh == null || _nodes.isEmpty) {
      return;
    }
    final shortlist = List<TurnNode>.from(_nodes)..sort(_compareNodes);
    final selected = shortlist.take(limit).toList(growable: false);
    if (selected.isEmpty) {
      return;
    }
    final now = DateTime.now();
    final stale = selected.any((node) {
      final availability = _availabilityLookup?.call(node.credentials.url);
      final checkedAt = availability?.checkedAt;
      if (checkedAt == null) {
        return true;
      }
      return now.difference(checkedAt) > _sharedHealthFreshness;
    });
    if (!stale) {
      return;
    }
    try {
      await refresh(
        selected.map((node) => node.credentials.url).toList(growable: false),
      );
      _recalculateActive();
    } catch (error) {
      _log('shortlist refresh failed error=$error');
    }
  }

  void reportSuccess(String url) {
    _findNode(url)?.markHealthy();
    _onSuccess?.call(url);
    _recalculateActive();
  }

  void reportFailure(String url) {
    _findNode(url)?.markUnhealthy();
    _onFailure?.call(url);
    _recalculateActive();
  }

  List<TurnNode> get nodes => List.unmodifiable(_nodes);

  bool? isHealthy(String url) {
    final node = _findNode(url);
    if (node == null) {
      return null;
    }
    return _effectiveHealthy(node);
  }

  List<TurnServerConfig> get serverConfigs => _nodes
      .map(
        (node) => TurnServerConfig(
          url: node.credentials.url,
          username: node.credentials.username,
          password: node.credentials.password,
          priority: node.priority,
        ),
      )
      .toList(growable: false);

  List<TurnServerConfig> get orderedServerConfigs {
    if (_nodes.isEmpty) {
      return const <TurnServerConfig>[];
    }
    final ordered = _orderedNodes();
    final healthy = ordered
        .where((node) => _effectiveHealthy(node) == true)
        .toList(growable: false);
    final source = healthy.isNotEmpty ? healthy : ordered;
    return source
        .map(
          (node) => TurnServerConfig(
            url: node.credentials.url,
            username: node.credentials.username,
            password: node.credentials.password,
            priority: node.priority,
          ),
        )
        .toList(growable: false);
  }

  List<TurnServerConfig> get healthyOrderedServerConfigs {
    if (_nodes.isEmpty) {
      return const <TurnServerConfig>[];
    }
    final ordered = _orderedNodes();
    final healthy = ordered
        .where((node) => _effectiveHealthy(node) == true)
        .toList(growable: false);
    return healthy
        .map(
          (node) => TurnServerConfig(
            url: node.credentials.url,
            username: node.credentials.username,
            password: node.credentials.password,
            priority: node.priority,
          ),
        )
        .toList(growable: false);
  }

  // ================================
  // INTERNAL LOGIC
  // ================================

  void _recalculateActive() {
    if (_nodes.isEmpty) {
      _active = null;
      return;
    }

    final ordered = _orderedNodes();
    final healthy = ordered.where((n) => _effectiveHealthy(n) == true).toList();

    if (healthy.isNotEmpty) {
      _active = healthy.first;
    } else {
      _active = ordered.first;
    }
  }

  void _startHealthMonitoring() {
    _healthTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _healthCheck(),
    );
  }

  void _healthCheck() {
    // Until a real TURN health probe exists, keep allocator state deterministic.
    // Health is updated via reportSuccess/reportFailure from real connection flow.
    _recalculateActive();
  }

  TurnNode? _findNode(String url) {
    try {
      return _nodes.firstWhere((n) => n.credentials.url == url);
    } catch (_) {
      return null;
    }
  }

  void _log(String message) {
    AppFileLogger.log('[turn_allocator] $message');
  }

  bool? _effectiveHealthy(TurnNode node) {
    final lookup = _availabilityLookup;
    if (lookup == null) {
      return node.isHealthy;
    }
    final shared = lookup(node.credentials.url);
    return shared?.isAvailable ?? true;
  }

  List<TurnNode> _orderedNodes() {
    final routed = _routingCandidates?.call() ?? const <String>[];
    if (routed.isNotEmpty) {
      final byUrl = {for (final node in _nodes) node.credentials.url: node};
      final selected = routed
          .map((url) => byUrl[url])
          .whereType<TurnNode>()
          .toList(growable: false);
      if (selected.isNotEmpty) return selected;
    }
    return List<TurnNode>.from(_nodes)..sort(_compareNodes);
  }

  int _compareNodes(TurnNode a, TurnNode b) {
    final aRank = _sortRank(a);
    final bRank = _sortRank(b);
    if (aRank != bRank) {
      return aRank.compareTo(bRank);
    }
    return b.score.compareTo(a.score);
  }

  int _sortRank(TurnNode node) {
    final lookup = _availabilityLookup;
    if (lookup == null) {
      return node.isHealthy ? 0 : 1;
    }
    final shared = lookup(node.credentials.url);
    final available = shared?.isAvailable;
    if (available == true) {
      return 0;
    }
    if (available == false) {
      return 2;
    }
    return available == null ? 1 : 2;
  }
}
