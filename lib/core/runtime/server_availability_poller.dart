// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:math';

import 'server_availability.dart';

typedef ServerAvailabilityProbe =
    Future<ServerAvailability> Function(String serverKey);

typedef ServerAvailabilitySeed = ServerAvailability Function(String serverKey);
typedef ServerAvailabilityLogger = void Function(String message);

class ServerAvailabilityPoller {
  final String providerKey;
  final List<String> Function() _serverKeysProvider;
  final ServerAvailabilityProbe _probe;
  final ServerAvailabilitySeed _seedAvailability;
  final Duration _healthyProbeInterval;
  final Duration _initialRetryDelay;
  final Duration _maxRetryDelay;
  final ServerAvailabilityLogger? _logger;

  final Map<String, ServerAvailability> _availabilityByKey =
      <String, ServerAvailability>{};
  final Map<String, int> _failureCountByKey = <String, int>{};
  final Map<String, DateTime> _nextProbeAtByKey = <String, DateTime>{};
  final Map<String, Future<void>> _probesByKey = <String, Future<void>>{};
  final StreamController<Map<String, ServerAvailability>> _controller =
      StreamController<Map<String, ServerAvailability>>.broadcast();

  Timer? _probeTimer;
  bool _disposed = false;
  bool _paused = false;

  ServerAvailabilityPoller({
    required this.providerKey,
    required List<String> Function() serverKeysProvider,
    required ServerAvailabilityProbe probe,
    required ServerAvailabilitySeed seedAvailability,
    required Duration healthyProbeInterval,
    Duration? initialRetryDelay,
    Duration? maxRetryDelay,
    ServerAvailabilityLogger? logger,
  }) : _serverKeysProvider = serverKeysProvider,
       _probe = probe,
       _seedAvailability = seedAvailability,
       _healthyProbeInterval = healthyProbeInterval,
       _initialRetryDelay = initialRetryDelay ?? healthyProbeInterval,
       _maxRetryDelay =
           maxRetryDelay ??
           Duration(seconds: max(healthyProbeInterval.inSeconds * 8, 30)),
       _logger = logger;

  Stream<Map<String, ServerAvailability>> get availabilityStream =>
      _controller.stream;

  Map<String, ServerAvailability> get availabilitySnapshot =>
      Map<String, ServerAvailability>.unmodifiable(_availabilityByKey);

  ServerAvailability availabilityFor(String serverKey) =>
      _availabilityByKey[serverKey] ?? const ServerAvailability.unknown();

  void overrideAvailability(String serverKey, ServerAvailability availability) {
    if (_disposed) {
      return;
    }
    _availabilityByKey[serverKey] = availability;
    _markNextProbe(serverKey, availability, DateTime.now());
    _emit();
    _scheduleNextProbe();
  }

  void syncKeys() {
    final activeKeys = _serverKeysProvider()
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet();
    final keysChanged =
        _availabilityByKey.keys.any((key) => !activeKeys.contains(key)) ||
        activeKeys.any((key) => !_availabilityByKey.containsKey(key));
    _availabilityByKey.removeWhere((key, _) => !activeKeys.contains(key));
    _failureCountByKey.removeWhere((key, _) => !activeKeys.contains(key));
    _nextProbeAtByKey.removeWhere((key, _) => !activeKeys.contains(key));
    _probesByKey.removeWhere((key, _) => !activeKeys.contains(key));
    for (final key in activeKeys) {
      _availabilityByKey.putIfAbsent(key, () => _seedAvailability(key));
      _nextProbeAtByKey.putIfAbsent(key, DateTime.now);
    }
    if (keysChanged) {
      _emit();
    }
    _scheduleNextProbe();
  }

  void start() {
    syncKeys();
    _scheduleNextProbe();
  }

  /// Stops scheduled probes while the foreground runtime is not interactive.
  /// A running probe is allowed to finish; callers must not start another one.
  void pause() {
    if (_disposed || _paused) {
      return;
    }
    _paused = true;
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  /// Restores scheduling without immediately creating a competing probe.
  /// The lifecycle owner performs the explicit, single-flight recovery probe.
  void resume() {
    if (_disposed || !_paused) {
      return;
    }
    _paused = false;
    _scheduleNextProbe();
  }

  Future<void> refreshAvailability() {
    return _refresh(force: true);
  }

  Future<void> refreshAvailabilityFor(
    List<String> selectedKeys, {
    bool force = false,
  }) {
    return _refresh(force: force, onlyKeys: selectedKeys);
  }

  Future<void> runScheduledRefresh() {
    return _refresh(force: false);
  }

  void dispose() {
    _disposed = true;
    _probeTimer?.cancel();
    _probesByKey.clear();
    _controller.close();
  }

  Future<void> _refresh({required bool force, List<String>? onlyKeys}) async {
    if (_disposed || _paused) {
      return;
    }

    syncKeys();
    final selected = onlyKeys == null
        ? _availabilityByKey.keys.toList(growable: false)
        : onlyKeys
              .map((item) => item.trim())
              .where(_availabilityByKey.containsKey)
              .toSet();
    final now = DateTime.now();
    final probes = <Future<void>>[];
    for (final key in selected) {
      final active = _probesByKey[key];
      if (active != null) {
        if (force || onlyKeys != null) probes.add(active);
      } else if (force || _isProbeDue(key, now)) {
        probes.add(_startProbe(key));
      }
    }
    _scheduleNextProbe();
    await Future.wait(probes);
  }

  Future<void> _startProbe(String key) {
    late final Future<void> probe;
    probe = _probeSafely(key)
        .then((availability) {
          // Configuration can remove and re-add this address during a probe.
          if (_paused || !identical(_probesByKey[key], probe)) return;
          final previous = _availabilityByKey[key];
          _availabilityByKey[key] = availability;
          _markNextProbe(key, availability, DateTime.now());
          if (!_sameAvailability(previous, availability)) {
            _emit();
          }
        })
        .whenComplete(() {
          if (!identical(_probesByKey[key], probe)) return;
          _probesByKey.remove(key);
          _scheduleNextProbe();
        });
    _probesByKey[key] = probe;
    return probe;
  }

  Future<ServerAvailability> _probeSafely(String key) async {
    try {
      return await _probe(key);
    } catch (error) {
      _log('probe failed provider=$providerKey kind=${error.runtimeType}');
      return ServerAvailability.unavailable(
        error: 'ошибка проверки',
        checkedAt: DateTime.now(),
      );
    }
  }

  bool _isProbeDue(String key, DateTime now) {
    final nextProbeAt = _nextProbeAtByKey[key];
    if (nextProbeAt == null) {
      return true;
    }
    return !nextProbeAt.isAfter(now);
  }

  void _markNextProbe(
    String key,
    ServerAvailability availability,
    DateTime now,
  ) {
    if (availability.isAvailable == true) {
      _failureCountByKey[key] = 0;
      _nextProbeAtByKey[key] = now.add(_healthyProbeInterval);
      return;
    }
    final nextFailureCount = (_failureCountByKey[key] ?? 0) + 1;
    _failureCountByKey[key] = nextFailureCount;
    final retryDelay = _retryDelayFor(nextFailureCount);
    _nextProbeAtByKey[key] = now.add(retryDelay);
  }

  Duration _retryDelayFor(int failureCount) {
    if (failureCount <= 1) {
      return _initialRetryDelay;
    }
    final multiplier = 1 << (failureCount - 1);
    final computedMs = _initialRetryDelay.inMilliseconds * multiplier;
    final cappedMs = min(computedMs, _maxRetryDelay.inMilliseconds);
    return Duration(milliseconds: cappedMs);
  }

  void _scheduleNextProbe() {
    _probeTimer?.cancel();
    if (_disposed || _paused) {
      return;
    }
    final keys = _serverKeysProvider()
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (keys.isEmpty) {
      return;
    }

    final now = DateTime.now();
    DateTime? earliest;
    for (final key in keys) {
      if (_probesByKey.containsKey(key)) continue;
      final next = _nextProbeAtByKey[key] ?? now;
      if (earliest == null || next.isBefore(earliest)) {
        earliest = next;
      }
    }
    if (earliest == null) {
      return;
    }
    final delay = earliest.isAfter(now)
        ? earliest.difference(now)
        : Duration.zero;
    _probeTimer = Timer(delay, () {
      unawaited(runScheduledRefresh());
    });
  }

  bool _sameAvailability(ServerAvailability? left, ServerAvailability? right) {
    if (identical(left, right)) {
      return true;
    }
    // `checkedAt` changes on every successful probe. Keep the fresh snapshot
    // for diagnostics, but do not wake every settings listener unless the
    // user-visible availability state has changed.
    return left?.isAvailable == right?.isAvailable;
  }

  void _emit() {
    if (_disposed || _controller.isClosed) {
      return;
    }
    _controller.add(Map<String, ServerAvailability>.from(_availabilityByKey));
  }

  void _log(String message) {
    _logger?.call(message);
  }
}
