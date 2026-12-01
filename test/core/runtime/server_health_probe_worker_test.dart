import 'dart:io';

import 'package:peerlink/core/runtime/server_health_probe_worker.dart';
import 'package:test/test.dart';

void main() {
  test(
    'Relay HTTP failure settles without waiting for an incomplete body',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final clients = <Socket>[];
      addTearDown(() async {
        for (final socket in clients) {
          socket.destroy();
        }
        await server.close();
      });
      server.listen((socket) {
        clients.add(socket);
        socket.listen((_) {
          socket.write(
            'HTTP/1.1 503 Service Unavailable\r\nContent-Length: 12\r\n\r\n{',
          );
        });
      });

      final result = await runServerHealthProbeInWorker(
        kind: ServerHealthProbeKind.relay,
        endpoint: 'http://127.0.0.1:${server.port}',
        timeout: const Duration(seconds: 4),
      ).timeout(const Duration(seconds: 2));
      expect(result.available, isFalse);
      expect(result.failure, ServerHealthProbeFailure.http);
      expect(result.httpStatus, HttpStatus.serviceUnavailable);
    },
  );

  test(
    'reports a timeout while reading an incomplete Push health response',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final clients = <Socket>[];
      addTearDown(() async {
        for (final socket in clients) {
          socket.destroy();
        }
        await server.close();
      });
      server.listen((socket) {
        clients.add(socket);
        var responded = false;
        socket.listen((_) {
          if (responded) return;
          responded = true;
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\n{');
        });
      });

      final result = await runServerHealthProbeInWorker(
        kind: ServerHealthProbeKind.push,
        endpoint: 'http://127.0.0.1:${server.port}',
        timeout: const Duration(milliseconds: 500),
      ).timeout(const Duration(seconds: 3));
      expect(result.available, isFalse);
      expect(result.failure, ServerHealthProbeFailure.timeout);
      expect(result.phase, ServerHealthProbePhase.responseBody);
      expect(result.httpStatus, HttpStatus.ok);
    },
  );

  test('reports a Push health timeout before response headers', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((_) {});

    final result = await runServerHealthProbeInWorker(
      kind: ServerHealthProbeKind.push,
      endpoint: 'http://127.0.0.1:${server.port}',
      timeout: const Duration(milliseconds: 500),
    ).timeout(const Duration(seconds: 3));
    expect(result.available, isFalse);
    expect(result.failure, ServerHealthProbeFailure.timeout);
    expect(result.phase, ServerHealthProbePhase.responseHeaders);
    expect(result.httpStatus, isNull);
  });

  test('classifies a completed Push health response by HTTP status', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var status = HttpStatus.serviceUnavailable;
    server.listen((request) async {
      expect(request.uri.path, '/health');
      request.response.statusCode = status;
      request.response.write('health');
      await request.response.close();
    });
    Future<ServerHealthProbeResult> probe() => runServerHealthProbeInWorker(
      kind: ServerHealthProbeKind.push,
      endpoint: 'http://127.0.0.1:${server.port}',
      timeout: const Duration(seconds: 2),
    );

    final failed = await probe();
    expect(failed.available, isFalse);
    expect(failed.failure, ServerHealthProbeFailure.http);
    expect(failed.httpStatus, HttpStatus.serviceUnavailable);

    status = HttpStatus.ok;
    final healthy = await probe();
    expect(healthy.available, isTrue);
    expect(healthy.failure, isNull);
    expect(healthy.httpStatus, HttpStatus.ok);
  });
}
