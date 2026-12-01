// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:ui';
import 'package:flutter/services.dart';
import '../../core/platform/native_diagnostic_handoff.dart';
import '../../core/runtime/app_file_logger.dart';
import '../../core/runtime/structured_diagnostic.dart';

/// Uses the already running engine. Native notification completion never waits
/// for this bridge or for a file flush. No protected root is created here.
Future<DiagnosticContext?> takeNseDiagnostics({
  Duration timeout = const Duration(milliseconds: 100),
}) async {
  const codec = StandardMethodCodec();
  final reply = Completer<Object?>();
  try {
    PlatformDispatcher.instance.sendPlatformMessage(
      'org.simplegear.peerlinkapp/nse_probe',
      codec.encodeMethodCall(const MethodCall('diagnostics')),
      (data) {
        if (reply.isCompleted) return;
        try {
          reply.complete(data == null ? null : codec.decodeEnvelope(data));
        } catch (_) {
          reply.complete(null);
        }
      },
    );
    return importNativeDiagnostics(
      AppFileLogger.instance.diagnostics,
      await reply.future.timeout(timeout),
    );
  } catch (_) {
    return null;
  }
}
