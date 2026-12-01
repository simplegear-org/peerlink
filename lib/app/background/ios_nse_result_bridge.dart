// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:developer' as developer;
import 'dart:ui';
import 'package:flutter/services.dart' show MethodCall, StandardMethodCodec;

/// Native deadline owns notification completion if delivery fails or hangs.
Future<bool> deliverNseProbeResult(
  bool passed,
  String failure, {
  Future<void> Function(bool, String)? send,
}) async {
  try {
    await (send ?? _sendResult)(
      passed,
      failure,
    ).timeout(const Duration(seconds: 1));
    return true;
  } catch (_) {
    developer.log('nse_dart_bridge_fail', name: 'peerlink.nse');
    return false;
  }
}

Future<void> _sendResult(bool passed, String failure) {
  const codec = StandardMethodCodec();
  final reply = Completer<void>();
  PlatformDispatcher.instance.sendPlatformMessage(
    'org.simplegear.peerlinkapp/nse_probe',
    codec.encodeMethodCall(
      MethodCall('complete', {'passed': passed, 'failure': failure}),
    ),
    (data) {
      try {
        if (data == null) throw StateError('NSE bridge unavailable');
        codec.decodeEnvelope(data);
        reply.complete();
      } catch (_) {
        reply.completeError(StateError('NSE bridge rejected result'));
      }
    },
  );
  return reply.future;
}
