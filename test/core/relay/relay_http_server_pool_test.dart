import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/relay/relay_http_server_pool.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/server_availability.dart';

void main() {
  test(
    'legacy health checks run concurrently and isolate endpoint errors',
    () async {
      final pending = <Uri, Completer<bool>>{};
      final pool = RelayHttpServerPool(
        httpsOnly: true,
        maxActiveRelayPool: 3,
        fetchPoolSize: 3,
        sharedHealthFreshness: const Duration(seconds: 12),
        log: (_) {},
        probeServerHealth: (candidate) =>
            (pending[candidate] = Completer<bool>()).future,
      )..configureServers(['https://a.test', 'https://b.test']);
      final refresh = pool.fetchTargets();
      expect(pending.length, 2);
      final candidates = pending.keys.toList();
      pending[candidates.last]!.complete(true);
      pending[candidates.first]!.completeError(TimeoutException('probe'));
      expect(await refresh, [candidates.last]);
    },
  );

  test(
    'multi-relay cooldown accepts only a newer positive health check',
    () async {
      final a = Uri.parse('https://first.test');
      final b = Uri.parse('https://second.test');
      final old = ServerAvailability.available(
        checkedAt: DateTime.now().subtract(const Duration(seconds: 1)),
      );
      final observed = {a.toString(): old, b.toString(): old};
      var refreshed = false;
      final pool = RelayHttpServerPool(
        httpsOnly: true,
        maxActiveRelayPool: 3,
        fetchPoolSize: 3,
        sharedHealthFreshness: const Duration(seconds: 12),
        log: (_) {},
        probeServerHealth: (_) async => false,
        availabilityLookup: (key) => observed[key],
        refreshAvailability: (_) async {
          refreshed = true;
          observed[a.toString()] = ServerAvailability.available(
            checkedAt: DateTime.now(),
          );
        },
      )..configureServers(observed.keys.toList());
      pool.markUnhealthy(a, 'timeout');
      pool.markUnhealthy(b, 'timeout');
      expect(pool.effectiveHealthy(a), false);
      final records = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: records.add,
        enabled: (_) => true,
      ).context();
      expect(await context.run(() => pool.writeTargets()), [a]);
      expect(refreshed, true);
      expect(pool.effectiveHealthy(b), false);
      observed[b.toString()] = ServerAvailability.available(
        checkedAt: DateTime.now(),
      );
      expect(await pool.fetchTargets(), [a]);
      final event = jsonDecode(records.single) as Map;
      expect(event['checkpoint'], 'relay_cooldown_cleared');
      expect(event['operation_id'], context.operationId);
      expect(event['endpoint_slot'], 'relay-1');
      expect(records.single, isNot(contains('first.test')));
    },
  );

  test('nested dispatch traces preserve relay failure classification', () {
    expect(
      classifyDiagnosticError(RelayUnavailableException()),
      DiagnosticReason.relayUnavailable,
    );
    expect(
      classifyDiagnosticError(RelayWriteException(RelayWriteReceipt.empty)),
      DiagnosticReason.quorumNotReached,
    );
  });
  test(
    'bounded probes all candidates concurrently and preserves selection order',
    () async {
      final pending = <Uri, Completer<bool>>{};
      final pool = RelayHttpServerPool(
        httpsOnly: true,
        maxActiveRelayPool: 3,
        fetchPoolSize: 3,
        sharedHealthFreshness: const Duration(seconds: 12),
        log: (_) {},
        probeServerHealth: (_) async => throw StateError('foreground probe'),
      );
      pool.configureServers([
        'https://one.test',
        'https://two.test',
        'https://three.test',
        'https://four.test',
      ]);
      final work = pool.boundedFetchTargets(
        checkAdmission: () {},
        probe: (uri) => (pending[uri] = Completer<bool>()).future,
      );
      expect(pending.length, 3); // No probe waits for an earlier candidate.
      final candidates = pending.keys.toList();
      pending[candidates[2]]!.complete(true);
      pending[candidates[0]]!.complete(false);
      pending[candidates[1]]!.complete(true);
      expect(await work, candidates.skip(1).toList());
    },
  );
  test('single failed relay is probed again on the next operation', () async {
    var probeCount = 0;
    final pool = RelayHttpServerPool(
      httpsOnly: false,
      maxActiveRelayPool: 3,
      fetchPoolSize: 3,
      sharedHealthFreshness: const Duration(seconds: 12),
      log: (_) {},
      probeServerHealth: (_) async {
        probeCount += 1;
        return true;
      },
    );
    pool.configureServers(const <String>['https://relay.example']);
    expect(
      pool.diagnosticSlot(
        Uri.parse('https://relay.example/relay/blob/upload/chunk'),
      ),
      1,
    );
    expect(pool.diagnosticSlot(Uri.parse('https://relay.example/')), 1);
    expect(pool.diagnosticSlot(Uri.parse('https://other.example/')), isNull);
    final server = RelayHttpServerPool.normalizeBase(
      'https://relay.example',
      httpsOnly: false,
    )!;
    pool.markUnhealthy(server, 'fetch timeout');

    final targets = await pool.fetchTargets();

    expect(probeCount, 1);
    expect(targets, <Uri>[server]);
  });

  test(
    'all unavailable shared relays are refreshed for a foreground operation',
    () async {
      var availability = ServerAvailability.unavailable(
        error: 'restart',
        checkedAt: DateTime.now(),
      );
      var refreshCount = 0;
      final pool = RelayHttpServerPool(
        httpsOnly: false,
        maxActiveRelayPool: 3,
        fetchPoolSize: 3,
        sharedHealthFreshness: const Duration(seconds: 12),
        log: (_) {},
        probeServerHealth: (_) async => false,
        availabilityLookup: (_) => availability,
        refreshAvailability: (_) async {
          refreshCount += 1;
          availability = ServerAvailability.available(
            checkedAt: DateTime.now(),
          );
        },
      );
      pool.configureServers(const <String>['https://relay.example']);

      final targets = await pool.fetchTargets();

      expect(refreshCount, 1);
      expect(targets.single.toString(), 'https://relay.example');
    },
  );

  test('reports real relay operation outcomes to availability owner', () {
    final observations = <ServerAvailability>[];
    final pool = RelayHttpServerPool(
      httpsOnly: false,
      maxActiveRelayPool: 3,
      fetchPoolSize: 3,
      sharedHealthFreshness: const Duration(seconds: 12),
      log: (_) {},
      probeServerHealth: (_) async => true,
    );
    pool.configureServers(const <String>['https://relay.example']);
    pool.setAvailabilityReporter((_, availability, _) {
      observations.add(availability);
    });
    final server = RelayHttpServerPool.normalizeBase(
      'https://relay.example',
      httpsOnly: false,
    )!;

    pool.markUnhealthy(server, 'timeout');
    pool.markHealthy(server);

    expect(observations.map((item) => item.isAvailable), [false, true]);
  });
}
