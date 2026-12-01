// SPDX-License-Identifier: MPL-2.0
import 'dart:ui';
import 'package:flutter/services.dart';
import '../../core/messaging/inbound_execution.dart';

/// Engine-local listener. Ordinary NSE does not import this compilation root.
void Function() bindNseCancellation(InboundCancellation cancellation) {
  const name = 'org.simplegear.peerlinkapp/nse_probe';
  const codec = StandardMethodCodec();
  channelBuffers.setListener(name, (data, reply) {
    if (data == null) {
      reply(null);
      return;
    }
    try {
      if (codec.decodeMethodCall(data).method != 'cancel') {
        reply(null);
        return;
      }
      cancellation.cancel();
      reply(codec.encodeSuccessEnvelope(true));
    } catch (_) {
      reply(codec.encodeErrorEnvelope(code: 'cancel'));
    }
  });
  return () => channelBuffers.clearListener(name);
}
