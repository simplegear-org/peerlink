import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/diagnostic_privacy.dart';

void main() {
  test(
    'Relay upload diagnostics contain only a fixed stage and HTTP status',
    () {
      for (final stage in ['chunk', 'complete']) {
        for (final status in [0, 200, 401, 413, 503]) {
          expect(
            sanitizedDiagnostic(
              '[relay_http] blob-upload result stage=$stage status=$status',
            ),
            'event=diagnostic category=relay_upload stage=$stage status=$status',
          );
        }
      }
      for (final value in ['503 PRIVATE', '999', 'PRIVATE', '503\nPRIVATE']) {
        expect(
          sanitizedDiagnostic(
            '[relay_http] blob-upload result stage=chunk status=$value',
          ),
          isNot(contains('category=relay_upload')),
        );
      }
    },
  );
  test('media timing accepts only finite stages and bounded numeric durations', () {
    expect(
      sanitizedDiagnostic('[media] timing stage=picker_import elapsed_ms=123'),
      'event=diagnostic category=media_timing stage=picker_import elapsed_ms=123',
    );
    for (final message in [
      '[media] timing stage=PRIVATE elapsed_ms=123',
      '[media] timing stage=picker_import elapsed_ms=PRIVATE',
      '[media] timing stage=picker_import elapsed_ms=123456789',
    ]) {
      expect(
        sanitizedDiagnostic(message),
        'event=diagnostic category=media event_code=UNCLASSIFIED_EVENT reason_code=none failure=false',
      );
    }
  });
  test('outbound diagnostics preserve only fixed stage and error kind', () {
    for (final stage in ['local', 'upload', 'reference', 'sent_commit']) {
      expect(
        sanitizedDiagnostic(
          '[chat_media] outgoing failure stage=$stage type=StateError',
        ),
        'event=diagnostic category=media_send stage=$stage failure=true kind=state',
      );
    }
    expect(
      sanitizedDiagnostic(
        '[chat_media] outgoing failure stage=PRIVATE type=StateError',
      ),
      'event=diagnostic category=chat_media event_code=UNCLASSIFIED_EVENT reason_code=none failure=false',
    );
    expect(
      sanitizedDiagnostic(
        '[chat_media] outgoing failure stage=upload type=PRIVATE',
      ),
      'event=diagnostic category=media_send stage=upload failure=true kind=other',
    );
  });
  test(
    'media guard diagnostics never serialize unknown exception messages',
    () {
      for (final guard in {
        'Media platform worker unavailable': 'worker_unavailable',
        'Encrypted media validation failed': 'validation_failed',
        'Media source changed during import': 'source_changed',
        'Picker recovery evidence budget exceeded': 'picker_budget',
        'PRIVATE_filename_token': 'state',
        'Media source changed during import\nPRIVATE_filename_token': 'state',
      }.entries) {
        final output = sanitizedDiagnostic(
          '[media] picker operation failed type='
          '${mediaFailureDiagnosticType(StateError(guard.key))}',
        );
        expect(
          output,
          'event=diagnostic category=media_send stage=picker '
          'failure=true kind=${guard.value}',
        );
        expect(output, isNot(contains('PRIVATE_filename_token')));
      }
    },
  );
  test('media failures retain only a finite stage and failure kind', () {
    for (final prefix in {
      '[media] picker operation failed type=': 'picker',
      '[chat_ui] enqueue media failed type=': 'enqueue',
    }.entries) {
      for (final kind in {
        'StateError': 'state',
        'ArgumentError': 'argument',
        'FileSystemException': 'file_system',
        'FormatException': 'format',
        'PlatformException': 'platform',
        'MissingPluginException': 'missing_plugin',
        'SqliteException': 'database',
        'PRIVATE_filename_token\n[chat] forged': 'other',
        'StateError PRIVATE_filename_token': 'other',
      }.entries) {
        expect(
          sanitizedDiagnostic('${prefix.key}${kind.key}'),
          'event=diagnostic category=media_send stage=${prefix.value} '
          'failure=true kind=${kind.value}',
        );
      }
    }
  });
  test('private producer values cannot cross the diagnostic boundary', () {
    const canary = 'PRIVATE_peer_message_token_filename_digest';
    for (final message in [
      '[chat_media] $canary',
      '[push] error=$canary\n[chat] forged-line',
      '[$canary] malformed payload',
      '/private/$canary.jpg',
      '{"payload_json":"$canary"}',
      '',
    ]) {
      for (final failure in [false, true]) {
        final output = sanitizedDiagnostic(message, failure: failure);
        expect(output, isNot(contains(canary)));
        expect(
          output,
          matches(
            r'^event=diagnostic category=[a-z_]+ event_code=UNCLASSIFIED_EVENT reason_code=(none|unclassified_error) failure=(true|false)$',
          ),
        );
        expect(output.endsWith('failure=$failure'), isTrue);
      }
    }
    expect(
      sanitizedDiagnostic('[chat_media] $canary'),
      'event=diagnostic category=chat_media event_code=UNCLASSIFIED_EVENT reason_code=none failure=false',
    );
    expect(
      sanitizedDiagnostic('[unknown] $canary'),
      'event=diagnostic category=runtime event_code=UNCLASSIFIED_EVENT reason_code=none failure=false',
    );
  });
}
