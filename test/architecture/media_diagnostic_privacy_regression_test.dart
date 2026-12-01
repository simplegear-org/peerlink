import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('raw developer sinks are restricted to reviewed infrastructure', () {
    const allowed = {
      'lib/core/runtime/app_file_logger.dart',
      'lib/core/runtime/diagnostic_log.dart',
      // Fixed synthetic NSE probe events and debug/profile aggregate timings.
      'lib/app/background/ios_nse_probe.dart',
      // Existing result bridge emits only this fixed marker, never raw errors.
      'lib/app/background/ios_nse_result_bridge.dart',
      'lib/ui/performance/ui_performance_telemetry.dart',
    };
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      if (file.readAsStringSync().contains("import 'dart:developer'")) {
        expect(allowed, contains(file.path), reason: file.path);
      }
    }
  });
  test('video fallback uses a fixed basename and logs no private metadata', () {
    final source = File(
      'lib/ui/screens/media_viewer_view.dart',
    ).readAsStringSync();
    expect(source, contains("createWritableMedia(extension: '.mp4')"));
    expect(source, isNot(contains("File('\${widget.message.fileName}")));
    expect(source, isNot(contains('video init failed messageId=')));
    expect(source, isNot(contains('file=\${file.path} error=')));
  });

  test('plain diagnostics never stringify errors or stack traces', () {
    final source = File(
      'lib/core/runtime/structured_diagnostic.dart',
    ).readAsStringSync();
    expect(source, contains('sanitizedDiagnostic(message, failure: failure)'));
    final schema = source
        .split('final encoded = jsonEncode({')
        .last
        .split('});')
        .first;
    expect(schema, isNot(contains('error.toString')));
    expect(schema, isNot(contains('stackTrace')));
    expect(schema, isNot(contains('message')));
  });

  test(
    'both Dart sinks sanitize messages and never forward errors or names',
    () {
      final wrapper = File(
        'lib/core/runtime/diagnostic_log.dart',
      ).readAsStringSync();
      expect(wrapper, contains('AppFileLogger.log('));
      expect(wrapper, isNot(contains('developer.log(')));
      final owner = File(
        'lib/core/runtime/app_file_logger.dart',
      ).readAsStringSync();
      expect(owner, contains('.legacy('));
      final sink = owner.split('developer.log(')[1].split(');').first;
      expect(sink, contains("name: 'PeerLink'"));
      expect(sink, isNot(contains('error: error')));
      expect(sink, isNot(contains('stackTrace: stackTrace')));
    },
  );
}
