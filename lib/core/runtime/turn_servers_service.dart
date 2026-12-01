// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'server_endpoint_normalizer.dart';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../node/node_capability_apis.dart';
import '../turn/turn_server_config.dart';
import '../turn/turn_priority_failure_policy.dart';
import 'app_file_logger.dart';
import 'server_availability.dart';
import 'server_availability_poller.dart';
import 'server_availability_provider.dart';
import 'server_runtime_utils.dart';
import 'storage_service.dart';

class TurnServersService implements ServerAvailabilityProvider {
  static const _storageKey = 'turn_servers';
  static const _healthyProbeInterval = Duration(seconds: 10);
  static const _defaultProbeTimeout = Duration(seconds: 4);

  final NetworkApi facade;
  final StorageService storage;
  final Duration _probeTimeout;
  final Future<List<InternetAddress>> Function(String host) _lookup;
  late final ServerAvailabilityPoller _poller;
  final TurnPriorityFailurePolicy _priorityPolicy = TurnPriorityFailurePolicy();

  final List<TurnServerConfig> servers = <TurnServerConfig>[];
  bool _disposed = false;
  bool _probingPaused = false;
  final _activeProbes = <_TurnProbeCancellation>{};
  static const _maxParallelAlternatives = 4;

  TurnServersService({
    required this.facade,
    required this.storage,
    Duration probeTimeout = _defaultProbeTimeout,
    Future<List<InternetAddress>> Function(String host)? lookup,
  }) : _probeTimeout = probeTimeout,
       _lookup = lookup ?? InternetAddress.lookup {
    _poller = ServerAvailabilityPoller(
      providerKey: providerKey,
      serverKeysProvider: () =>
          servers.map((entry) => entry.url).toList(growable: false),
      probe: _probeServer,
      seedAvailability: _initialAvailabilityForUrl,
      healthyProbeInterval: _healthyProbeInterval,
      logger: (message) => AppFileLogger.log('[turn_service] $message'),
    );
  }

  ApplicationStateBox get _settings => storage.getSettings();

  @override
  String get providerKey => 'turn';

  @override
  List<String> get serverKeys =>
      List<String>.unmodifiable(servers.map((entry) => entry.url));

  /// Restores durable configuration without probes or runtime operations.
  void restoreLocal() {
    servers
      ..clear()
      ..addAll(_load());
  }

  @override
  Future<void> initialize() async {
    restoreLocal();
    _logServers('initialize:loaded', servers);
    _poller.syncKeys();
    await _persist();
    _priorityPolicy.replaceBasePriorities(servers);
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
    facade.turnAllocator.setCallbacks(
      onSuccess: reportConnectionSuccess,
      onFailure: reportConnectionFailure,
    );
    _poller.start();
    unawaited(refreshAvailability());
  }

  /// Отмечает неудачу подключения к TURN серверу и автоматически понижает приоритет
  void reportConnectionFailure(String url) {
    _priorityPolicy.reportFailure(url);
    unawaited(facade.configureTurnServers(getServersWithAdjustedPriorities()));
    _poller.overrideAvailability(
      url,
      ServerAvailability.unavailable(
        error: 'ошибка подключения',
        checkedAt: DateTime.now(),
      ),
    );
  }

  /// Сбрасывает счетчик неудач для успешного сервера
  void reportConnectionSuccess(String url) {
    _priorityPolicy.reportSuccess(url);
    unawaited(facade.configureTurnServers(getServersWithAdjustedPriorities()));
    _poller.overrideAvailability(
      url,
      ServerAvailability.available(checkedAt: DateTime.now()),
    );
  }

  /// Возвращает список серверов с актуальными приоритетами
  List<TurnServerConfig> getServersWithAdjustedPriorities() {
    return _priorityPolicy.apply(servers);
  }

  /// Очистить статистику неудач для всех серверов (для тестирования)
  void resetFailureStats() {
    _priorityPolicy.reset();
    facade.configureTurnServers(getServersWithAdjustedPriorities());
    unawaited(refreshAvailability());
  }

  /// Получить статистику по серверам для отладки
  Map<String, Map<String, dynamic>> getServerStats() {
    return {
      for (final server in servers)
        server.url: {
          'priority': server.priority,
          'adjustedPriority': _priorityPolicy.priorityFor(server.url),
          'failureCount': _priorityPolicy.failureCountFor(server.url),
          'lastFailure': _priorityPolicy
              .lastFailureFor(server.url)
              ?.toIso8601String(),
        },
    };
  }

  Future<void> add(TurnServerConfig server) async {
    final normalized = _normalizeServerConfig(server);
    if (normalized.url.isEmpty ||
        servers.any((entry) => entry.url == normalized.url)) {
      return;
    }
    servers.add(normalized);
    _priorityPolicy.rememberBasePriority(normalized);
    _poller.syncKeys();
    await _persist();
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
    unawaited(refreshAvailability());
  }

  Future<void> remove(String url) async {
    final normalized = normalizeTurnsEndpoint(url);
    if (normalized == null) {
      return;
    }
    servers.removeWhere((entry) => entry.url == normalized);
    _priorityPolicy.forget(normalized);
    _poller.syncKeys();
    await _persist();
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
  }

  Future<void> replace(List<TurnServerConfig> next) async {
    servers
      ..clear()
      ..addAll(
        next.map((entry) {
          final normalized = _normalizeServerConfig(entry);
          if (normalized.url.isEmpty) {
            return null;
          }
          return normalized;
        }).whereType<TurnServerConfig>(),
      );
    _logServers('replace:normalized', servers);
    _priorityPolicy
      ..reset()
      ..replaceBasePriorities(servers);
    _poller.syncKeys();
    await _persist();
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
    unawaited(refreshAvailability());
  }

  Future<void> merge(List<TurnServerConfig> incoming) async {
    for (final server in incoming) {
      final normalized = _normalizeServerConfig(server);
      if (normalized.url.isEmpty) {
        continue;
      }
      if (normalized.url.isEmpty ||
          servers.any((entry) => entry.url == normalized.url)) {
        continue;
      }
      servers.add(normalized);
      _priorityPolicy.rememberBasePriority(normalized);
    }
    _logServers('merge:result', servers);
    _poller.syncKeys();
    await _persist();
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
    unawaited(refreshAvailability());
  }

  Future<void> putFirst(TurnServerConfig server) async {
    final normalized = _normalizeServerConfig(server);
    if (normalized.url.isEmpty) {
      return;
    }
    servers.removeWhere((entry) => entry.url == normalized.url);
    servers.insert(0, normalized);
    _priorityPolicy.rememberBasePriority(normalized);
    _poller.syncKeys();
    await _persist();
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
    unawaited(refreshAvailability());
  }

  Future<void> putFirstMany(List<TurnServerConfig> incoming) async {
    final normalized = incoming
        .map(_normalizeServerConfig)
        .whereType<TurnServerConfig>()
        .where((server) => server.url.isNotEmpty)
        .toList(growable: false);
    if (normalized.isEmpty) {
      return;
    }
    for (final server in normalized.reversed) {
      servers.removeWhere((entry) => entry.url == server.url);
      servers.insert(0, server);
      _priorityPolicy.rememberBasePriority(server);
    }
    _logServers('putFirstMany:result', servers);
    _poller.syncKeys();
    await _persist();
    await facade.configureTurnServers(getServersWithAdjustedPriorities());
    unawaited(refreshAvailability());
  }

  @override
  Stream<Map<String, ServerAvailability>> get availabilityStream =>
      _poller.availabilityStream;

  @override
  Map<String, ServerAvailability> get availabilitySnapshot =>
      _poller.availabilitySnapshot;

  @override
  ServerAvailability availabilityFor(String url) =>
      _poller.availabilityFor(url);

  @override
  Future<void> refreshAvailability() async {
    if (_disposed) {
      return;
    }
    await _poller.refreshAvailability();
  }

  void pauseProbing() {
    _probingPaused = true;
    _poller.pause();
    _cancelProbes();
  }

  void resumeProbing() {
    if (_disposed) return;
    _probingPaused = false;
    _poller.resume();
  }

  void _cancelProbes() {
    for (final probe in _activeProbes.toList()) {
      probe.cancel();
    }
  }

  Future<void> refreshAvailabilityFor(List<String> selectedUrls) async {
    if (_disposed) {
      return;
    }
    await _poller.refreshAvailabilityFor(selectedUrls);
  }

  @override
  void dispose() {
    _disposed = true;
    _poller.dispose();
    _cancelProbes();
  }

  List<TurnServerConfig> _load() {
    final raw = _settings.get(_storageKey);
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map((entry) {
            final config = TurnServerConfig.fromJson(
              Map<String, dynamic>.from(entry),
            );
            final normalized = _normalizeServerConfig(config);
            if (normalized.url.isEmpty) {
              return null;
            }
            return normalized;
          })
          .whereType<TurnServerConfig>()
          .fold<List<TurnServerConfig>>(<TurnServerConfig>[], (acc, item) {
            if (acc.any((existing) => existing.url == item.url)) {
              return acc;
            }
            acc.add(item);
            return acc;
          })
          .toList(growable: false);
    }
    return facade.turnServers
        .map((entry) {
          final normalized = _normalizeServerConfig(entry);
          if (normalized.url.isEmpty) {
            return null;
          }
          return normalized;
        })
        .whereType<TurnServerConfig>()
        .fold<List<TurnServerConfig>>(<TurnServerConfig>[], (acc, item) {
          if (acc.any((existing) => existing.url == item.url)) {
            return acc;
          }
          acc.add(item);
          return acc;
        })
        .toList(growable: false);
  }

  Future<void> _persist() async {
    await _settings.put(
      _storageKey,
      servers.map((entry) => entry.toJson()).toList(growable: false),
    );
  }

  ServerAvailability _initialAvailabilityForUrl(String raw) {
    final normalized = normalizeTurnsEndpoint(raw);
    if (normalized == null || normalized.isEmpty) {
      return ServerAvailability.unavailable(
        error: 'некорректный адрес',
        checkedAt: DateTime.now(),
      );
    }
    return const ServerAvailability.unknown();
  }

  TurnServerConfig _normalizeServerConfig(TurnServerConfig server) {
    final normalizedUrl = normalizeTurnsEndpoint(server.url) ?? '';
    final normalizedUsername = server.username.trim().isEmpty
        ? 'peerlink'
        : server.username.trim();
    final normalizedPassword = server.password.isEmpty
        ? 'peerlink'
        : server.password;
    return server.copyWith(
      url: normalizedUrl,
      username: normalizedUsername,
      password: normalizedPassword,
    );
  }

  static String? normalizeTurnsEndpoint(String input) =>
      ServerEndpointNormalizer.normalizeTurn(input);

  Future<ServerAvailability> _probeServer(String rawUrl) async {
    if (_disposed || _probingPaused) {
      return const ServerAvailability.unknown();
    }
    final cancellation = _TurnProbeCancellation();
    _activeProbes.add(cancellation);
    try {
      final segments = rawUrl
          .split(';')
          .map((entry) => entry.trim())
          .where((entry) => entry.isNotEmpty)
          .toList(growable: false);
      if (segments.isEmpty) {
        return ServerAvailability.unavailable(
          error: 'пустой адрес',
          checkedAt: DateTime.now(),
        );
      }

      var succeeded = false;
      var next = 0;
      final errors = List<String?>.filled(segments.length, null);
      Future<void> worker() async {
        while (!cancellation.isCancelled && next < segments.length) {
          final index = next++;
          try {
            errors[index] = await _probeTurnSegment(
              segments[index],
              cancellation,
            );
          } catch (error) {
            errors[index] = ServerRuntimeUtils.shortError(error);
          }
          if (!cancellation.isCancelled && errors[index] == null) {
            succeeded = true;
            cancellation.cancel();
          }
        }
      }

      // Keep the per-key poller slot until admitted workers settle.
      await Future.wait(List.generate(
        min(_maxParallelAlternatives, segments.length),
        (_) => worker(),
      ));
      if (_disposed ||
          _probingPaused ||
          (cancellation.isCancelled && !succeeded)) {
        return const ServerAvailability.unknown();
      }
      final error = succeeded ? null : errors.last;
      if (error == null) {
        return ServerAvailability.available(checkedAt: DateTime.now());
      }
      return ServerAvailability.unavailable(
        error: error,
        checkedAt: DateTime.now(),
      );
    } catch (error) {
      return ServerAvailability.unavailable(
        error: ServerRuntimeUtils.shortError(error),
        checkedAt: DateTime.now(),
      );
    } finally {
      cancellation.cancel();
      _activeProbes.remove(cancellation);
    }
  }

  Future<String?> _probeTurnSegment(
    String segment,
    _TurnProbeCancellation cancellation,
  ) async {
    if (cancellation.isCancelled) return 'probe cancelled';
    Uri uri;
    String scheme;
    String host;
    int port;
    String transport;

    try {
      uri = Uri.parse(segment);
      scheme = uri.scheme.toLowerCase();
      host = _extractTurnHost(uri);
      port = _extractTurnPort(uri, scheme: scheme);
      transport = (uri.queryParameters['transport'] ?? '').toLowerCase();
    } on FormatException catch (error) {
      return 'invalid TURN URL: ${error.message}';
    }

    if ((scheme != 'turn' && scheme != 'turns') || host.isEmpty) {
      return 'invalid TURN URL';
    }
    if (!_isSafeTurnHost(host)) {
      return 'invalid TURN host';
    }
    if (scheme == 'turns' || transport == 'tcp' || transport.isEmpty) {
      final elapsed = Stopwatch()..start();
      final tls = scheme == 'turns';
      final failure = tls ? 'turns probe timeout' : 'tcp probe timeout';
      final task = tls
          ? SecureSocket.startConnect(
              host,
              port,
              onBadCertificate: (_) => ServerRuntimeUtils.isIpAddressHost(host),
            )
          : Socket.startConnect(host, port);
      final socket = await _connectionTaskWithTimeout(task, cancellation);
      final budget = _probeTimeout - elapsed.elapsed;
      if (socket == null) return failure;
      if (cancellation.isCancelled || budget <= Duration.zero) {
        socket.destroy();
        return failure;
      }
      final ok = await _probeStreamSocket(socket, budget, cancellation);
      return ok ? null : failure;
    }

    if (transport == 'udp') {
      final ok = await _probeUdp(host, port, cancellation);
      return ok ? null : 'udp probe timeout';
    }

    return 'unsupported transport=$transport';
  }

  Future<T?> _connectionTaskWithTimeout<T extends Socket>(
    Future<ConnectionTask<T>> taskFuture,
    _TurnProbeCancellation cancellation,
  ) {
    final completer = Completer<T?>();
    Timer? timeoutTimer;
    ConnectionTask<T>? task;
    var timedOut = false;

    void completeAsTimeout() {
      timedOut = true;
      if (!completer.isCompleted) {
        completer.complete(null);
      }
      try {
        task?.cancel();
      } catch (_) {}
    }

    void completeError(Object error, StackTrace stackTrace) {
      timeoutTimer?.cancel();
      if (timedOut || completer.isCompleted) {
        return;
      }
      completer.completeError(error, stackTrace);
    }

    timeoutTimer = Timer(_probeTimeout, completeAsTimeout);
    final detach = cancellation.listen(completeAsTimeout);

    try {
      taskFuture.then((nextTask) {
        task = nextTask;
        if (timedOut) {
          try {
            nextTask.cancel();
          } catch (_) {}
        }
        nextTask.socket.then((socket) {
          timeoutTimer?.cancel();
          if (timedOut || completer.isCompleted) {
            socket.destroy();
            return;
          }
          completer.complete(socket);
        }, onError: completeError);
      }, onError: completeError);
    } catch (error, stackTrace) {
      completeError(error, stackTrace);
    }

    return completer.future.whenComplete(() {
      timeoutTimer?.cancel();
      detach();
    });
  }

  bool _isSafeTurnHost(String host) {
    return ServerRuntimeUtils.isSafeHost(host);
  }

  String _extractTurnHost(Uri uri) {
    if (uri.host.isNotEmpty) {
      return uri.host.trim();
    }
    final path = uri.path.trim();
    if (path.isEmpty) {
      return '';
    }
    if (path.startsWith('[')) {
      final closing = path.indexOf(']');
      if (closing <= 1) {
        return '';
      }
      return path.substring(1, closing).trim();
    }
    final lastColon = path.lastIndexOf(':');
    if (lastColon > 0) {
      return path.substring(0, lastColon).trim();
    }
    return path;
  }

  int _extractTurnPort(Uri uri, {required String scheme}) {
    if (uri.hasPort) {
      return uri.port;
    }
    final defaultPort = scheme == 'turns' ? 5349 : 3478;
    final path = uri.path.trim();
    if (path.isEmpty) {
      return defaultPort;
    }
    if (path.startsWith('[')) {
      final closing = path.indexOf(']');
      if (closing == -1 || closing == path.length - 1) {
        return defaultPort;
      }
      final suffix = path.substring(closing + 1);
      if (!suffix.startsWith(':')) {
        return defaultPort;
      }
      return int.tryParse(suffix.substring(1).trim()) ?? defaultPort;
    }
    final lastColon = path.lastIndexOf(':');
    if (lastColon <= 0 || lastColon == path.length - 1) {
      return defaultPort;
    }
    return int.tryParse(path.substring(lastColon + 1).trim()) ?? defaultPort;
  }

  Future<bool> _probeUdp(
    String host,
    int port,
    _TurnProbeCancellation cancellation,
  ) {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? subscription;
    final completer = Completer<bool>();
    Timer? timeoutTimer;
    var timedOut = false;

    void cleanup() {
      unawaited(subscription?.cancel() ?? Future<void>.value());
      try {
        socket?.close();
      } catch (_) {}
    }

    void complete(bool value) {
      if (completer.isCompleted) {
        return;
      }
      timeoutTimer?.cancel();
      cleanup();
      completer.complete(value);
    }

    timeoutTimer = Timer(_probeTimeout, () {
      timedOut = true;
      complete(false);
    });

    final detach = cancellation.listen(() {
      timedOut = true;
      complete(false);
    });

    Future<void> setup() async {
      try {
        if (timedOut) return;
        final addresses = await _lookup(host);
        if (timedOut) return;
        if (addresses.isEmpty) {
          complete(false);
          return;
        }
        final target = addresses.first;
        final bound = socket = await RawDatagramSocket.bind(
          target.type == InternetAddressType.IPv6
              ? InternetAddress.anyIPv6
              : InternetAddress.anyIPv4,
          0,
        );
        if (timedOut) {
          cleanup();
          return;
        }
        bound.readEventsEnabled = true;
        subscription = bound.listen(
          (event) {
            if (event != RawSocketEvent.read || completer.isCompleted) return;
            final datagram = bound.receive();
            if (datagram?.address == target && datagram?.port == port) {
              complete(true);
            }
          },
          onError: (Object _) => complete(false),
          onDone: () => complete(false),
        );
        bound.send(_buildStunBindingRequest(), target, port);
      } catch (_) {
        complete(false);
      }
    }

    unawaited(setup());
    return completer.future.whenComplete(detach);
  }

  Future<bool> _probeStreamSocket(
    Socket socket,
    Duration timeout,
    _TurnProbeCancellation cancellation,
  ) {
    StreamSubscription<Uint8List>? subscription;
    final completer = Completer<bool>();
    Timer? timeoutTimer;

    void cleanup() {
      timeoutTimer?.cancel();
      unawaited(subscription?.cancel() ?? Future<void>.value());
      try {
        socket.destroy();
      } catch (_) {}
    }

    void complete(bool value) {
      if (completer.isCompleted) {
        return;
      }
      cleanup();
      completer.complete(value);
    }

    timeoutTimer = Timer(timeout, () => complete(false));
    final detach = cancellation.listen(() => complete(false));
    if (cancellation.isCancelled) {
      return completer.future.whenComplete(detach);
    }

    try {
      subscription = socket.listen(
        (data) {
          if (data.isNotEmpty) {
            complete(true);
          }
        },
        onError: (_) => complete(false),
        onDone: () => complete(false),
        cancelOnError: true,
      );
      socket.add(_buildStunBindingRequest());
      unawaited(
        socket.flush().then<void>(
          (_) {},
          onError: (Object _) => complete(false),
        ),
      );
    } catch (_) {
      complete(false);
    }

    return completer.future.whenComplete(detach);
  }

  List<int> _buildStunBindingRequest() {
    final bytes = BytesBuilder();
    bytes.add(const <int>[0x00, 0x01]);
    bytes.add(const <int>[0x00, 0x00]);
    bytes.add(const <int>[0x21, 0x12, 0xA4, 0x42]);
    final random = Random.secure();
    bytes.add(List<int>.generate(12, (_) => random.nextInt(256)));
    return bytes.toBytes();
  }

  void _logServers(String phase, List<TurnServerConfig> items) {
    AppFileLogger.log(
      '[turn_service] $phase count=${items.length} urls=${items.map((e) => e.url).join(',')}',
    );
  }
}

/// Cancellation of one endpoint's alternative probes.
class _TurnProbeCancellation {
  final _listeners = <void Function()>{};
  bool isCancelled = false;

  void Function() listen(void Function() listener) {
    if (isCancelled) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void cancel() {
    if (isCancelled) return;
    isCancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }
}
