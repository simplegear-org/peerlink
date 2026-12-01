import 'package:peerlink/core/runtime/infrastructure_routing_service.dart';
import 'package:peerlink/core/runtime/server_availability.dart';
import 'package:peerlink/core/runtime/server_availability_service.dart';
import 'package:test/test.dart';

void main() {
  test(
    'prefers healthy compatible endpoint over unhealthy and applies hint',
    () {
      final availability = ServerAvailabilityService();
      availability.reconcileConfigured(
        serverType: InfrastructureServerType.push,
        configuredEndpoints: const [
          'https://dead',
          'https://slow',
          'https://hint',
        ],
      );
      for (final endpoint in const [
        'https://dead',
        'https://slow',
        'https://hint',
      ]) {
        availability.observe(
          serverType: InfrastructureServerType.push,
          endpoint: endpoint,
          availability: ServerAvailability.available(),
          source: 'test',
        );
      }
      availability.observe(
        serverType: InfrastructureServerType.push,
        endpoint: 'https://dead',
        availability: ServerAvailability.unavailable(error: 'timeout'),
        source: 'test',
      );
      availability.observe(
        serverType: InfrastructureServerType.push,
        endpoint: 'https://dead',
        availability: ServerAvailability.unavailable(error: 'timeout'),
        source: 'test',
      );
      final routing = InfrastructureRoutingService(availability: availability);
      for (final endpoint in const ['https://slow', 'https://hint']) {
        routing.configureEndpointPolicy(
          serverType: InfrastructureServerType.push,
          endpoint: endpoint,
          policy: const InfrastructureEndpointPolicy(capabilities: {'push-v1'}),
        );
      }

      final plan = routing.getCandidates(
        InfrastructureServerType.push,
        const InfrastructureRoutingContext(
          operation: InfrastructureOperation.pushEvent,
          requiredCapabilities: {'push-v1'},
          previousSuccessfulEndpoint: 'https://hint',
          replicationPolicy: RoutingReplicationPolicy(
            requiredSuccesses: 1,
            maxTargets: 3,
          ),
        ),
      );

      expect(plan.candidates.map((candidate) => candidate.endpoint), [
        'https://hint',
        'https://slow',
      ]);
      expect(plan.requiredSuccesses, 1);
      expect(routing.lastPlans[InfrastructureOperation.pushEvent], same(plan));
    },
  );

  test('returns only one endpoint when operation disallows failover', () {
    final availability = ServerAvailabilityService();
    availability.reconcileConfigured(
      serverType: InfrastructureServerType.turn,
      configuredEndpoints: const ['turn:a', 'turn:b'],
    );
    final routing = InfrastructureRoutingService(availability: availability);

    final plan = routing.getCandidates(
      InfrastructureServerType.turn,
      const InfrastructureRoutingContext(
        operation: InfrastructureOperation.turnAllocate,
        failoverPolicy: RoutingFailoverPolicy.none,
      ),
    );

    expect(plan.candidates, hasLength(1));
  });
}
