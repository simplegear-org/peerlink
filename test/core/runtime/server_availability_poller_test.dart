import 'dart:async';

import 'package:peerlink/core/runtime/server_availability.dart';
import 'package:peerlink/core/runtime/server_availability_poller.dart';
import 'package:test/test.dart';

void main() {
  test(
    'publishes individual endpoints and joins only matching probes',
    () async {
      final keys = ['slow', 'healthy'];
      final attempts = <String>[];
      final pending = Completer<ServerAvailability>();
      final poller = ServerAvailabilityPoller(
        providerKey: 'push',
        serverKeysProvider: () => keys,
        probe: (key) async {
          attempts.add(key);
          if (key == 'slow') return pending.future;
          return ServerAvailability.available();
        },
        seedAvailability: (_) => const ServerAvailability.unknown(),
        healthyProbeInterval: const Duration(days: 1),
      );
      addTearDown(poller.dispose);
      addTearDown(() {
        if (!pending.isCompleted) {
          pending.complete(ServerAvailability.unavailable(error: 'timeout'));
        }
      });

      final batch = poller.refreshAvailability();
      await poller
          .refreshAvailabilityFor(['healthy'])
          .timeout(const Duration(seconds: 2));
      expect(poller.availabilityFor('healthy').isAvailable, isTrue);
      expect(poller.availabilityFor('slow').isAvailable, isNull);

      keys.add('new');
      await poller
          .refreshAvailabilityFor(['new'], force: true)
          .timeout(const Duration(seconds: 2));
      expect(poller.availabilityFor('new').isAvailable, isTrue);

      final joined = poller.refreshAvailabilityFor(['slow'], force: true);
      expect(attempts, ['slow', 'healthy', 'new']);
      pending.complete(ServerAvailability.unavailable(error: 'timeout'));
      await Future.wait([batch, joined]);
      expect(poller.availabilityFor('slow').isAvailable, isFalse);
    },
  );

  test(
    'discards a late probe for an address removed and added again',
    () async {
      final keys = ['address'];
      final stale = Completer<ServerAvailability>();
      var attempts = 0;
      final poller = ServerAvailabilityPoller(
        providerKey: 'push',
        serverKeysProvider: () => keys,
        probe: (_) async {
          if (++attempts == 1) return stale.future;
          return ServerAvailability.available();
        },
        seedAvailability: (_) => const ServerAvailability.unknown(),
        healthyProbeInterval: const Duration(days: 1),
      );
      addTearDown(poller.dispose);
      addTearDown(() {
        if (!stale.isCompleted) {
          stale.complete(ServerAvailability.unavailable(error: 'timeout'));
        }
      });

      final original = poller.refreshAvailability();
      keys.clear();
      poller.syncKeys();
      keys.add('address');
      await poller.refreshAvailability().timeout(const Duration(seconds: 2));
      expect(poller.availabilityFor('address').isAvailable, isTrue);

      stale.complete(ServerAvailability.unavailable(error: 'late result'));
      await original;
      expect(poller.availabilityFor('address').isAvailable, isTrue);
    },
  );

  test(
    'does not emit a UI update when availability state is unchanged',
    () async {
      final poller = ServerAvailabilityPoller(
        providerKey: 'test',
        serverKeysProvider: () => <String>['relay-a'],
        probe: (_) async =>
            ServerAvailability.available(checkedAt: DateTime.now()),
        seedAvailability: (_) => const ServerAvailability.unknown(),
        healthyProbeInterval: const Duration(days: 1),
      );
      addTearDown(poller.dispose);

      var updates = 0;
      final subscription = poller.availabilityStream.listen((_) => updates++);
      addTearDown(subscription.cancel);

      await poller.refreshAvailability();
      await poller.refreshAvailability();

      expect(
        updates,
        2,
      ); // Initial sync plus the unknown → available transition.
    },
  );

  test(
    'scheduled refresh respects retry backoff for unavailable servers',
    () async {
      final serverKeys = <String>['relay-a'];
      var probeCount = 0;
      final poller = ServerAvailabilityPoller(
        providerKey: 'test',
        serverKeysProvider: () => serverKeys,
        probe: (_) async {
          probeCount += 1;
          return ServerAvailability.unavailable(
            error: 'offline',
            checkedAt: DateTime.now(),
          );
        },
        seedAvailability: (_) => const ServerAvailability.unknown(),
        healthyProbeInterval: const Duration(milliseconds: 20),
        initialRetryDelay: const Duration(milliseconds: 40),
        maxRetryDelay: const Duration(milliseconds: 100),
      );
      addTearDown(poller.dispose);

      poller.syncKeys();
      await poller.refreshAvailability();
      expect(probeCount, 1);

      await Future<void>.delayed(const Duration(milliseconds: 10));
      await poller.runScheduledRefresh();
      expect(probeCount, 1);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(probeCount, greaterThanOrEqualTo(2));
    },
  );

  test('pause suppresses scheduled and explicit probes until resume', () async {
    var probeCount = 0;
    final poller = ServerAvailabilityPoller(
      providerKey: 'test',
      serverKeysProvider: () => <String>['relay-a'],
      probe: (_) async {
        probeCount += 1;
        return ServerAvailability.available(checkedAt: DateTime.now());
      },
      seedAvailability: (_) => const ServerAvailability.unknown(),
      healthyProbeInterval: const Duration(milliseconds: 10),
    );
    addTearDown(poller.dispose);

    poller.start();
    poller.pause();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await poller.refreshAvailability();
    expect(probeCount, 0);

    poller.resume();
    await poller.refreshAvailability();
    expect(probeCount, 1);
  });
}
