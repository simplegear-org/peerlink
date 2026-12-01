import 'package:peerlink/core/runtime/server_availability.dart';
import 'package:peerlink/core/runtime/server_availability_service.dart';
import 'package:test/test.dart';

void main() {
  test('repeated snapshots do not count the same failed probe twice', () {
    final service = ServerAvailabilityService();
    const endpoint = 'https://push.example';
    service.reconcileConfigured(
      serverType: InfrastructureServerType.push,
      configuredEndpoints: const [endpoint],
    );
    final checkedAt = DateTime(2026, 11, 27);
    final failed = ServerAvailability.unavailable(
      error: 'timeout',
      checkedAt: checkedAt,
    );
    for (var observation = 0; observation < 2; observation++) {
      service.observe(
        serverType: InfrastructureServerType.push,
        endpoint: endpoint,
        availability: failed,
        source: 'push_probe',
      );
    }
    expect(service.snapshot().single.consecutiveFailures, 1);
    expect(service.snapshot().single.state, InfrastructureServerState.degraded);

    service.observe(
      serverType: InfrastructureServerType.push,
      endpoint: endpoint,
      availability: ServerAvailability.available(
        checkedAt: checkedAt.subtract(const Duration(seconds: 1)),
      ),
      source: 'push_probe',
    );
    expect(service.snapshot().single.state, InfrastructureServerState.degraded);
  });

  test('healthy push candidate excludes known unhealthy endpoint', () {
    final service = ServerAvailabilityService();
    service.reconcileConfigured(
      serverType: InfrastructureServerType.push,
      configuredEndpoints: const [
        'https://peerlink.club',
        'https://tangash.org',
      ],
    );
    service.observe(
      serverType: InfrastructureServerType.push,
      endpoint: 'https://peerlink.club',
      availability: ServerAvailability.unavailable(error: 'timeout'),
      source: 'push_probe',
    );
    service.observe(
      serverType: InfrastructureServerType.push,
      endpoint: 'https://peerlink.club',
      availability: ServerAvailability.unavailable(error: 'timeout'),
      source: 'push_probe',
    );
    service.observe(
      serverType: InfrastructureServerType.push,
      endpoint: 'https://tangash.org',
      availability: ServerAvailability.available(),
      source: 'push_probe',
    );

    expect(
      service
          .candidates(InfrastructureServerType.push)
          .map((item) => item.endpoint),
      ['https://tangash.org'],
    );
  });

  test('disabled endpoint remains observable but is never a candidate', () {
    final service = ServerAvailabilityService();
    service.reconcileConfigured(
      serverType: InfrastructureServerType.relay,
      configuredEndpoints: const ['https://relay.example'],
      enabledEndpoints: const [],
    );

    expect(service.snapshot().single.state, InfrastructureServerState.disabled);
    expect(service.candidates(InfrastructureServerType.relay), isEmpty);
  });

  test('restores fresh configured health but ignores stale metadata', () {
    final now = DateTime(2026, 9, 30, 12);
    final service = ServerAvailabilityService(clock: () => now);
    service.reconcileConfigured(
      serverType: InfrastructureServerType.relay,
      configuredEndpoints: const ['https://relay.example'],
    );
    service.restorePersisted([
      {
        'type': 'relay',
        'endpoint': 'https://relay.example',
        'state': 'unhealthy',
        'failures': 2,
        'lastProbeAt': now
            .subtract(const Duration(minutes: 2))
            .toIso8601String(),
      },
    ], maxAge: const Duration(minutes: 15));
    expect(
      service.snapshot().single.state,
      InfrastructureServerState.unhealthy,
    );
  });

  test('retains a sanitized failure reason and clears it on success', () {
    final service = ServerAvailabilityService();
    service.reconcileConfigured(
      serverType: InfrastructureServerType.push,
      configuredEndpoints: const ['https://push.example'],
    );

    service.observe(
      serverType: InfrastructureServerType.push,
      endpoint: 'https://push.example',
      availability: ServerAvailability.unavailable(
        error:
            'POST https://push.example/send?token=secret token=secret timeout',
      ),
      source: 'push_event',
      latencyMs: 42,
    );

    final failed = service.snapshot().single;
    expect(failed.lastLatencyMs, 42);
    expect(failed.lastFailureReason, contains('<endpoint>'));
    expect(failed.lastFailureReason, isNot(contains('secret')));

    service.observe(
      serverType: InfrastructureServerType.push,
      endpoint: 'https://push.example',
      availability: ServerAvailability.available(),
      source: 'push_event',
    );
    expect(service.snapshot().single.lastFailureReason, isNull);
  });
}
