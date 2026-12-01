// SPDX-License-Identifier: MPL-2.0

/// Native sensor/lifecycle boundary. No call or media policy lives in the port.
abstract interface class CallProximityPort {
  Stream<bool> get nearEar;
  Future<void> start(String sessionId);
  Future<void> stop();
}
