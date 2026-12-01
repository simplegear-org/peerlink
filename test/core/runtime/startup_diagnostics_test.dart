import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';

void main() {
  test('formats a sanitized comparable startup marker', () {
    expect(
      StartupDiagnostics.format(
        stage: 'storage:init:done',
        engineRole: 'foreground',
        platform: 'android',
        processId: 42,
        isolateId: 'main',
        monotonicMicros: 1234,
        rssBytes: 4096,
      ),
      '[startup_diag] stage=storage:init:done platform=android pid=42 '
      'isolate=main engine=foreground monotonic_us=1234 rss_bytes=4096',
    );
  });

  test('keeps unavailable RSS explicit without adding application data', () {
    final marker = StartupDiagnostics.format(
      stage: 'fcm_background_engine:start',
      engineRole: 'background_fcm',
      platform: 'ios',
      processId: 7,
      isolateId: 'push',
      monotonicMicros: 0,
      rssBytes: null,
    );

    expect(marker, contains('rss_bytes=unavailable'));
    expect(marker, isNot(contains('payload')));
    expect(marker, isNot(contains('token')));
  });
}
