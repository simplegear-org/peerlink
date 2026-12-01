import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/node/node_facade.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/turn_servers_service.dart';
import 'package:peerlink/core/turn/turn_server_config.dart';

void main() {
  test(
    'a stalled UDP lookup releases the endpoint for the next refresh',
    () async {
      final stalled = Completer<List<InternetAddress>>();
      var attempts = 0;
      const url = 'turn:stalled.test:3478?transport=udp';
      final service = TurnServersService(
        facade: _FakeNodeFacade(),
        storage: StorageService(),
        probeTimeout: const Duration(milliseconds: 50),
        lookup: (_) async => ++attempts == 1 ? stalled.future : [],
      );
      addTearDown(service.dispose);
      addTearDown(() => stalled.complete(<InternetAddress>[]));
      service.servers.add(
        const TurnServerConfig(url: url, username: '', password: ''),
      );

      await service.refreshAvailability().timeout(const Duration(seconds: 2));
      expect(service.availabilityFor(url).isAvailable, isFalse);
      await service.refreshAvailability();
      expect(attempts, 2);
    },
  );

  test(
    'a TCP alternative can succeed while UDP DNS is still pending',
    () async {
      final stalled = Completer<List<InternetAddress>>();
      final tcp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      tcp.listen((socket) {
        sockets.add(socket);
        socket.listen((_) => socket.add(const [1]), onError: (Object _) {});
      });
      addTearDown(() async {
        stalled.complete(<InternetAddress>[]);
        for (final socket in sockets) {
          socket.destroy();
        }
        await tcp.close();
      });
      final url =
          'turn:stalled.test:3478?transport=udp;'
          'turn:127.0.0.1:${tcp.port}?transport=tcp';
      final service = TurnServersService(
        facade: _FakeNodeFacade(),
        storage: StorageService(),
        probeTimeout: const Duration(seconds: 4),
        lookup: (_) => stalled.future,
      );
      addTearDown(service.dispose);
      service.servers.add(
        TurnServerConfig(url: url, username: '', password: ''),
      );

      await service.refreshAvailability().timeout(const Duration(seconds: 2));
      expect(service.availabilityFor(url).isAvailable, isTrue);
      expect(stalled.isCompleted, isFalse);
    },
  );

  test('dispose cancels stalled UDP probe without waiting for DNS', () async {
    final stalled = Completer<List<InternetAddress>>();
    final started = Completer<void>();
    const url = 'turn:stalled.test:3478?transport=udp';
    final service = TurnServersService(
      facade: _FakeNodeFacade(),
      storage: StorageService(),
      probeTimeout: const Duration(seconds: 10),
      lookup: (_) {
        started.complete();
        return stalled.future;
      },
    );
    service.servers.add(
      const TurnServerConfig(url: url, username: '', password: ''),
    );
    final refresh = service.refreshAvailability();
    await started.future;
    service.dispose();
    await refresh.timeout(const Duration(seconds: 1));
    stalled.complete([InternetAddress.loopbackIPv4]);
    await Future<void>.delayed(Duration.zero);
  });

  test('add normalizes turn host to turn default port', () async {
    expect(
      TurnServersService.normalizeTurnsEndpoint('turn.example.org'),
      'turn:turn.example.org:3478?transport=tcp',
    );
  });

  test(
    'normalizeTurnsEndpoint migrates legacy turns port 5349 to turn 3478',
    () async {
      expect(
        TurnServersService.normalizeTurnsEndpoint(
          'turns:213.171.27.236:5349?transport=tcp',
        ),
        'turns:213.171.27.236:5349?transport=tcp',
      );
    },
  );

  test('normalizeTurnsEndpoint preserves explicit udp transport', () async {
    expect(
      TurnServersService.normalizeTurnsEndpoint(
        'turn:turn.example.org:3478?transport=udp',
      ),
      'turn:turn.example.org:3478?transport=udp',
    );
  });

  test(
    'refreshAvailability treats silent UDP TURN probe as unavailable',
    () async {
      const url = 'turn:127.0.0.1:9?transport=udp';
      final service = TurnServersService(
        facade: _FakeNodeFacade(),
        storage: StorageService(),
        probeTimeout: const Duration(milliseconds: 20),
      );
      addTearDown(service.dispose);
      service.servers.add(
        const TurnServerConfig(url: url, username: '', password: ''),
      );

      await service.refreshAvailability();

      final availability = service.availabilityFor(url);
      expect(availability.isAvailable, isFalse);
      expect(availability.error, contains('udp probe timeout'));
    },
  );

  test(
    'refreshAvailability treats silent TCP TURN probe as unavailable',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close();
      });
      final connections = <Socket>[];
      final subscription = server.listen((socket) {
        connections.add(socket);
      });
      addTearDown(() async {
        await subscription.cancel();
        for (final socket in connections) {
          socket.destroy();
        }
      });

      final url = 'turn:127.0.0.1:${server.port}?transport=tcp';
      final service = TurnServersService(
        facade: _FakeNodeFacade(),
        storage: StorageService(),
        probeTimeout: const Duration(milliseconds: 40),
      );
      addTearDown(service.dispose);
      service.servers.add(
        TurnServerConfig(url: url, username: '', password: ''),
      );

      await service.refreshAvailability();

      final availability = service.availabilityFor(url);
      expect(availability.isAvailable, isFalse);
      expect(availability.error, contains('tcp probe timeout'));
    },
  );
}

class _FakeNodeFacade implements NodeFacade {
  final List<TurnServerConfig> configuredTurnServers = <TurnServerConfig>[];

  @override
  List<TurnServerConfig> get turnServers =>
      List<TurnServerConfig>.unmodifiable(configuredTurnServers);

  @override
  Future<void> configureTurnServers(List<TurnServerConfig> servers) async {
    configuredTurnServers
      ..clear()
      ..addAll(servers);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
