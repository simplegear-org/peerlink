import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/runtime/push_servers_service.dart';
import 'package:peerlink/core/runtime/server_health_coordinator.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/turn/turn_server_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Relay, TURN and Push publish while Bootstrap is still waiting',
    () async {
      final bootstrap = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => bootstrap.close(force: true));
      bootstrap.listen((_) {});

      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      http.listen((request) async {
        await request.drain<void>();
        request.response.write('{}');
        await request.response.close();
      });

      final turn = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await turn.close();
      });
      turn.listen((socket) {
        sockets.add(socket);
        socket.listen((_) => socket.add(const [1]), onError: (Object _) {});
      });

      final coordinator = ServerHealthCoordinator(
        facade: _NetworkApi(),
        storage: StorageService(),
      );
      addTearDown(coordinator.dispose);
      final bootstrapUrl = 'ws://127.0.0.1:${bootstrap.port}';
      final httpUrl = 'http://127.0.0.1:${http.port}';
      final turnUrl = 'turn:127.0.0.1:${turn.port}?transport=tcp';
      coordinator.bootstrap.endpoints.add(bootstrapUrl);
      coordinator.relay.endpoints.add(httpUrl);
      coordinator.push.entries.add(PushServerEntry(endpoint: httpUrl));
      coordinator.turn.servers.add(
        TurnServerConfig(url: turnUrl, username: '', password: ''),
      );

      final ready = Future.wait([
        coordinator.relayAvailabilityStream.firstWhere(
          (states) => states[httpUrl]?.isAvailable == true,
        ),
        coordinator.turnAvailabilityStream.firstWhere(
          (states) => states[turnUrl]?.isAvailable == true,
        ),
        coordinator.pushAvailabilityStream.firstWhere(
          (states) => states[httpUrl]?.isAvailable == true,
        ),
      ]).timeout(const Duration(seconds: 3));
      final logs = <String>[];
      final diagnostic = DiagnosticLogger(
        console: (_) {},
        file: logs.add,
        enabled: (_) => true,
      ).context();
      final refresh = diagnostic.run(coordinator.refreshAll);
      try {
        await ready;
        expect(
          coordinator.bootstrapAvailabilityFor(bootstrapUrl).isAvailable,
          isNull,
        );
      } finally {
        await bootstrap.close(force: true);
        await refresh;
      }
      expect(
        coordinator.bootstrapAvailabilityFor(bootstrapUrl).isAvailable,
        isFalse,
      );
      final records = logs
          .map((line) => jsonDecode(line) as Map)
          .where((event) => event['event_code'] == 'SERVER_HEALTH_REFRESH');
      final starts = records.where((event) => event['result'] == 'start');
      expect(
        starts.map((event) => event['checkpoint']),
        unorderedEquals([
          'bootstrap_health_probe',
          'relay_health_probe',
          'turn_health_probe',
          'push_health_refresh',
        ]),
      );
      for (final start in starts) {
        final correlated = records.where(
          (event) => event['operation_id'] == start['operation_id'],
        );
        expect(correlated.map((event) => event['result']), [
          'start',
          'success',
        ]);
        expect(
          correlated.every((event) => event['run_id'] == diagnostic.runId),
          isTrue,
        );
      }
      expect(logs.join(), isNot(contains('127.0.0.1')));
    },
  );

  test(
    'disposed coordinator is not reused and cannot clear its replacement',
    () async {
      final storage = StorageService();
      final facade = _NetworkApi();
      final first = ServerHealthCoordinator(facade: facade, storage: storage);

      await first.dispose();

      final replacement = ServerHealthCoordinator(
        facade: facade,
        storage: storage,
      );
      expect(replacement, isNot(same(first)));

      await first.dispose();

      final current = ServerHealthCoordinator(facade: facade, storage: storage);
      expect(current, same(replacement));
      await replacement.dispose();
    },
  );
}

class _NetworkApi extends Fake implements NetworkApi {}
