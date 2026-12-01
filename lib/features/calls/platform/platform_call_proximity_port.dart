// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../application/call_proximity_port.dart';

class PlatformCallProximityPort implements CallProximityPort {
  PlatformCallProximityPort({MethodChannel? methods, EventChannel? events})
    : _methods =
          methods ??
          MethodChannel(
            defaultTargetPlatform == TargetPlatform.iOS
                ? 'peerlink/media_audio/methods'
                : 'peerlink/call_proximity/methods',
          ),
      _events = events ?? const EventChannel('peerlink/call_proximity/events');

  final MethodChannel _methods;
  final EventChannel _events;
  String? _sessionId;

  @override
  Stream<bool> get nearEar => _events
      .receiveBroadcastStream()
      .where(
        (event) =>
            event is Map &&
            event['sessionId'] == _sessionId &&
            _sessionId != null &&
            event['near'] is bool,
      )
      .map((event) => (event as Map)['near'] as bool);

  @override
  Future<void> start(String sessionId) async {
    _sessionId = sessionId;
    await _methods
        .invokeMethod<void>('setCallProximityMonitoring', {
          'enabled': true,
          'sessionId': sessionId,
        })
        .timeout(const Duration(seconds: 3));
  }

  @override
  Future<void> stop() async {
    _sessionId = null;
    await _methods
        .invokeMethod<void>('setCallProximityMonitoring', {'enabled': false})
        .timeout(const Duration(seconds: 3));
  }
}
