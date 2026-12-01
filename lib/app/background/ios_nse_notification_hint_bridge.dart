// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:ui';
import 'package:flutter/services.dart';
import '../../features/notifications/application/notification_message_hint.dart';

/// Uses the existing NSE engine bridge without ServicesBinding or plugins.
Future<NotificationMessageHint?> takeNseNotificationHint() async {
  const codec = StandardMethodCodec();
  final reply = Completer<Object?>();
  try {
    PlatformDispatcher.instance.sendPlatformMessage(
      'org.simplegear.peerlinkapp/nse_probe',
      codec.encodeMethodCall(const MethodCall('notificationHint')),
      (data) {
        if (reply.isCompleted) return;
        try {
          reply.complete(data == null ? null : codec.decodeEnvelope(data));
        } catch (_) {
          reply.complete(null);
        }
      },
    );
    return NotificationMessageHint.fromWire(
      await reply.future.timeout(const Duration(milliseconds: 200)),
    );
  } catch (_) {
    return null;
  }
}
