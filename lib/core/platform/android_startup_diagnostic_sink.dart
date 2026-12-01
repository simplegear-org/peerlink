import 'package:flutter/services.dart';

import '../runtime/app_file_logger.dart';
import 'native_diagnostic_handoff.dart';

/// Release-visible Android diagnostics; accepts only preformatted startup data.
class AndroidStartupDiagnosticSink {
  const AndroidStartupDiagnosticSink();

  Future<void> emit(String marker) async {
    try {
      await const MethodChannel(
        'peerlink/startup_diagnostics',
      ).invokeMethod<void>('mark', marker);
      final batch = await const MethodChannel('peerlink/native_diagnostics')
          .invokeMethod<Object?>('drain')
          .timeout(const Duration(milliseconds: 100));
      importNativeDiagnostics(AppFileLogger.instance.diagnostics, batch);
    } on MissingPluginException {
      // Headless engines and unit tests do not own an Activity bridge.
    } catch (error, stackTrace) {
      AppFileLogger.log(
        'Android startup diagnostic sink unavailable',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
