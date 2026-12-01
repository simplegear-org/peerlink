// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'server_availability_service.dart';

enum InfrastructureOperation {
  relayStore,
  relayFetch,
  relayBlobUpload,
  relayBlobFetch,
  pushEvent,
  pushDeviceRegistration,
  bootstrapConnect,
  turnAllocate,
}

enum RoutingFailoverPolicy { none, ordered }

class RoutingReplicationPolicy {
  const RoutingReplicationPolicy({
    required this.requiredSuccesses,
    required this.maxTargets,
  }) : assert(requiredSuccesses > 0),
       assert(maxTargets > 0),
       assert(requiredSuccesses <= maxTargets);

  final int requiredSuccesses;
  final int maxTargets;

  static const oneOfOne = RoutingReplicationPolicy(
    requiredSuccesses: 1,
    maxTargets: 1,
  );
}

/// Static protocol metadata owned by runtime configuration, never by UI.
class InfrastructureEndpointPolicy {
  const InfrastructureEndpointPolicy({
    this.priority = 0,
    this.capabilities = const <String>{},
  });

  final int priority;
  final Set<String> capabilities;
}

/// Typed request for endpoint selection. It describes an operation, not a URL.
class InfrastructureRoutingContext {
  const InfrastructureRoutingContext({
    required this.operation,
    this.requiredCapabilities = const <String>{},
    this.previousSuccessfulEndpoint,
    this.failoverPolicy = RoutingFailoverPolicy.ordered,
    this.replicationPolicy = RoutingReplicationPolicy.oneOfOne,
  });

  final InfrastructureOperation operation;
  final Set<String> requiredCapabilities;
  final String? previousSuccessfulEndpoint;
  final RoutingFailoverPolicy failoverPolicy;
  final RoutingReplicationPolicy replicationPolicy;
}

class InfrastructureRoutingPlan {
  const InfrastructureRoutingPlan({
    required this.serverType,
    required this.context,
    required this.candidates,
  });

  final InfrastructureServerType serverType;
  final InfrastructureRoutingContext context;
  final List<InfrastructureServerAvailability> candidates;

  int get requiredSuccesses => context.replicationPolicy.requiredSuccesses;
  int get maxTargets => context.replicationPolicy.maxTargets;
}

/// Central selector for all infrastructure server types.
///
/// It owns only operation policy and endpoint protocol metadata. Runtime health
/// remains exclusively in [ServerAvailabilityService].
class InfrastructureRoutingService {
  InfrastructureRoutingService({
    required ServerAvailabilityService availability,
  }) : _availability = availability;

  final ServerAvailabilityService _availability;
  final Map<String, InfrastructureEndpointPolicy> _endpointPolicies = {};
  final Map<InfrastructureOperation, InfrastructureRoutingPlan> _lastPlans = {};

  Map<InfrastructureOperation, InfrastructureRoutingPlan> get lastPlans =>
      Map<InfrastructureOperation, InfrastructureRoutingPlan>.unmodifiable(
        _lastPlans,
      );

  void configureEndpointPolicy({
    required InfrastructureServerType serverType,
    required String endpoint,
    required InfrastructureEndpointPolicy policy,
  }) {
    _endpointPolicies[_key(serverType, endpoint)] = policy;
  }

  void removeEndpointPolicy({
    required InfrastructureServerType serverType,
    required String endpoint,
  }) {
    _endpointPolicies.remove(_key(serverType, endpoint));
  }

  InfrastructureRoutingPlan getCandidates(
    InfrastructureServerType serverType,
    InfrastructureRoutingContext context,
  ) {
    final eligible = _availability.candidates(serverType).where((record) {
      final policy = _endpointPolicies[_key(serverType, record.endpoint)];
      return context.requiredCapabilities.every(
        (capability) => policy?.capabilities.contains(capability) ?? false,
      );
    }).toList();

    eligible.sort((left, right) => _compare(left, right, context));
    final maxTargets = context.failoverPolicy == RoutingFailoverPolicy.none
        ? 1
        : context.replicationPolicy.maxTargets;
    final plan = InfrastructureRoutingPlan(
      serverType: serverType,
      context: context,
      candidates: List<InfrastructureServerAvailability>.unmodifiable(
        eligible.take(maxTargets),
      ),
    );
    _lastPlans[context.operation] = plan;
    return plan;
  }

  int _compare(
    InfrastructureServerAvailability left,
    InfrastructureServerAvailability right,
    InfrastructureRoutingContext context,
  ) {
    final leftHint = left.endpoint == context.previousSuccessfulEndpoint;
    final rightHint = right.endpoint == context.previousSuccessfulEndpoint;
    if (leftHint != rightHint) return leftHint ? -1 : 1;

    final priority = _policyFor(
      right,
    ).priority.compareTo(_policyFor(left).priority);
    if (priority != 0) return priority;

    final leftLatency = left.lastLatencyMs ?? _unknownLatency;
    final rightLatency = right.lastLatencyMs ?? _unknownLatency;
    final latency = leftLatency.compareTo(rightLatency);
    if (latency != 0) return latency;
    return left.endpoint.compareTo(right.endpoint);
  }

  InfrastructureEndpointPolicy _policyFor(
    InfrastructureServerAvailability record,
  ) =>
      _endpointPolicies[_key(record.serverType, record.endpoint)] ??
      const InfrastructureEndpointPolicy();

  String _key(InfrastructureServerType type, String endpoint) =>
      '${type.name}:${endpoint.trim()}';

  static const int _unknownLatency = 1 << 30;
}
