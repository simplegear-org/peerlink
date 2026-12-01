// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

enum ServerHealthProbeKind { bootstrap, relay, push }

enum ServerHealthProbePhase { connection, responseHeaders, responseBody }

enum ServerHealthProbeFailure {
  timeout,
  socket,
  tls,
  http,
  invalidAddress,
  unexpected,
}

class ServerHealthProbeResult {
  const ServerHealthProbeResult._({
    required this.available,
    this.error,
    this.longRetention,
    this.phase,
    this.failure,
    this.httpStatus,
  });

  final bool available;
  final String? error;
  final bool? longRetention;
  final ServerHealthProbePhase? phase;
  final ServerHealthProbeFailure? failure;
  final int? httpStatus;
}

/// Runs socket-opening health probes outside the foreground UI isolate.
///
/// The result deliberately contains only availability and a short diagnostic;
/// endpoint data, credentials and response bodies never cross the boundary.
Future<ServerHealthProbeResult> runServerHealthProbeInWorker({
  required ServerHealthProbeKind kind,
  required String endpoint,
  required Duration timeout,
  bool readCapabilities = false,
}) => Isolate.run(() => _runProbe(kind, endpoint, timeout, readCapabilities));

Future<ServerHealthProbeResult> _runProbe(
  ServerHealthProbeKind kind,
  String endpoint,
  Duration timeout,
  bool readCapabilities,
) async {
  try {
    switch (kind) {
      case ServerHealthProbeKind.bootstrap:
        return await _bootstrapProbe(endpoint, timeout);
      case ServerHealthProbeKind.relay:
        return await _relayProbe(endpoint, timeout, readCapabilities);
      case ServerHealthProbeKind.push:
        return await _pushProbe(endpoint, timeout);
    }
  } catch (error) {
    return _probeFailure(error, timeout: timeout);
  }
}

Future<ServerHealthProbeResult> _bootstrapProbe(
  String endpoint,
  Duration timeout,
) async {
  final uri = Uri.parse(endpoint);
  final client = HttpClient();
  final elapsed = Stopwatch()..start();
  if (uri.scheme == 'wss') {
    client.badCertificateCallback = (cert, host, port) => host == uri.host;
  }
  try {
    final socket = await WebSocket.connect(
      endpoint,
      customClient: client,
    ).timeout(timeout);
    final remaining = timeout - elapsed.elapsed;
    // A successful upgrade proves reachability even if the peer ignores close.
    await socket.close().timeout(remaining, onTimeout: () {});
    return const ServerHealthProbeResult._(available: true);
  } finally {
    client.close(force: true);
  }
}

Future<ServerHealthProbeResult> _relayProbe(
  String endpoint,
  Duration timeout,
  bool readCapabilities,
) async {
  final uri = Uri.parse(endpoint);
  final client = HttpClient();
  final elapsed = Stopwatch()..start();
  _enableHostMatchingBadCertificate(client, uri);
  try {
    final health = await _probeHttp(
      client: client,
      uri: uri.resolve('/health'),
      method: 'GET',
      timeout: timeout,
    );
    if (!health.available) return health;
    final probe = await _probeHttp(
      client: client,
      uri: uri.resolve('/relay/probe'),
      method: 'POST',
      timeout: timeout - elapsed.elapsed,
      body: utf8.encode('{"v":"1","client":"peerlink-health-check"}'),
    );
    if (!probe.available || !readCapabilities) return probe;
    final remaining = timeout - elapsed.elapsed;
    if (remaining <= Duration.zero) return probe;
    try {
      final supported = await _readRetention(client, uri).timeout(remaining);
      return ServerHealthProbeResult._(
        available: true,
        longRetention: supported,
      );
    } catch (_) {
      return probe;
    }
  } finally {
    client.close(force: true);
  }
}

Future<bool> _readRetention(HttpClient client, Uri base) async {
  final request = await client.getUrl(base.resolve('/relay/capabilities'));
  request.followRedirects = false;
  final response = await request.close();
  if (response.statusCode != HttpStatus.ok) return false;
  final bytes = <int>[];
  await for (final chunk in response) {
    if (bytes.length + chunk.length > 16384) return false;
    bytes.addAll(chunk);
  }
  final data = jsonDecode(utf8.decode(bytes));
  return data is Map &&
      data['service'] == 'peerlink-relay' &&
      data['features'] is Map &&
      data['features']['perEnvelopeTtl'] == true &&
      data['limits'] is Map &&
      data['limits']['maxMessageTtlSeconds'] is int &&
      data['limits']['maxMessageTtlSeconds'] >= 2592000;
}

Future<ServerHealthProbeResult> _pushProbe(
  String endpoint,
  Duration timeout,
) async {
  final uri = Uri.parse(endpoint);
  final client = HttpClient();
  _enableHostMatchingBadCertificate(client, uri);
  try {
    return await _probeHttp(
      client: client,
      uri: uri.resolve('/health'),
      method: 'GET',
      timeout: timeout,
    );
  } finally {
    client.close(force: true);
  }
}

Future<ServerHealthProbeResult> _probeHttp({
  required HttpClient client,
  required Uri uri,
  required String method,
  required Duration timeout,
  List<int>? body,
}) async {
  var phase = ServerHealthProbePhase.connection;
  int? httpStatus;
  Future<int> requestStatus() async {
    final request = switch (method) {
      'POST' => await client.postUrl(uri),
      _ => await client.getUrl(uri),
    };
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(body);
    }
    phase = ServerHealthProbePhase.responseHeaders;
    final response = await request.close();
    httpStatus = response.statusCode;
    phase = ServerHealthProbePhase.responseBody;
    if (httpStatus == HttpStatus.ok) await response.drain<void>();
    return response.statusCode;
  }

  try {
    if (timeout <= Duration.zero) throw TimeoutException('Health probe budget');
    final status = await requestStatus().timeout(timeout);
    final available = status == HttpStatus.ok;
    return ServerHealthProbeResult._(
      available: available,
      error: available
          ? null
          : "${method == 'POST' ? 'probe' : 'health'} status $status",
      phase: available ? null : ServerHealthProbePhase.responseHeaders,
      failure: available ? null : ServerHealthProbeFailure.http,
      httpStatus: status,
    );
  } catch (error) {
    return _probeFailure(
      error,
      timeout: timeout,
      phase: phase,
      httpStatus: httpStatus,
    );
  }
}

void _enableHostMatchingBadCertificate(HttpClient client, Uri uri) {
  if (uri.scheme == 'https') {
    client.badCertificateCallback = (cert, host, port) => host == uri.host;
  }
}

ServerHealthProbeResult _probeFailure(
  Object error, {
  required Duration timeout,
  ServerHealthProbePhase? phase,
  int? httpStatus,
}) {
  final (failure, message) = switch (error) {
    TimeoutException() => (
      ServerHealthProbeFailure.timeout,
      'таймаут проверки ${timeout.inSeconds}с',
    ),
    SocketException() => (ServerHealthProbeFailure.socket, 'ошибка соединения'),
    TlsException() => (ServerHealthProbeFailure.tls, 'ошибка TLS'),
    HttpException() => (ServerHealthProbeFailure.http, 'ошибка ответа HTTP'),
    FormatException() || ArgumentError() => (
      ServerHealthProbeFailure.invalidAddress,
      'некорректный адрес',
    ),
    _ => (ServerHealthProbeFailure.unexpected, 'ошибка проверки'),
  };
  return ServerHealthProbeResult._(
    available: false,
    error: message,
    phase: phase,
    failure: failure,
    httpStatus: httpStatus,
  );
}
