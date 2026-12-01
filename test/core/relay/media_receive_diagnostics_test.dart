import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/relay/media_receive_diagnostics.dart';
import 'package:peerlink/core/runtime/diagnostic_privacy.dart';

void main() {
  test(
    'pending operation records start before completion and preserves result',
    () async {
      final events = <String>[];
      final pending = Completer<Object>();
      final value = Object();
      final result = traceMediaReceive(
        MediaReceiveStage.save,
        () => pending.future,
        emit: (message) => events.add(sanitizedDiagnostic(message)),
      );
      expect(events, hasLength(1));
      expect(events.single, contains('stage=save result=start'));
      pending.complete(value);
      expect(await result, same(value));
      expect(events, hasLength(2));
      expect(events.last, contains('stage=save result=success'));
    },
  );

  test(
    'sync and async failures preserve exception and only log finite kind',
    () async {
      for (final asyncFailure in [false, true]) {
        final events = <String>[];
        final error = StateError('PRIVATE_filename_key_plaintext');
        await expectLater(
          traceMediaReceive<void>(MediaReceiveStage.decrypt, () {
            if (asyncFailure) return Future<void>.error(error);
            throw error;
          }, emit: (message) => events.add(sanitizedDiagnostic(message))),
          throwsA(same(error)),
        );
        expect(events.last, contains('stage=decrypt result=failure'));
        expect(events.last, endsWith('kind=state'));
        expect(events.join(), isNot(contains('PRIVATE')));
      }
    },
  );

  test('every production stage survives sanitizer, injected values do not', () {
    for (final stage in MediaReceiveStage.values) {
      expect(
        sanitizedDiagnostic(
          '[relay_media] receive stage=${stage.name} event=start elapsed_ms=0 type=none',
        ),
        contains('category=media_receive stage=${stage.name} result=start'),
      );
    }
    for (final value in [
      'stage=PRIVATE event=start elapsed_ms=0 type=none',
      'stage=save event=PRIVATE elapsed_ms=0 type=none',
      'stage=save event=start elapsed_ms=PRIVATE type=none',
      'stage=save event=start elapsed_ms=123456789 type=none',
      'stage=save event=start elapsed_ms=1 type=none\nPRIVATE',
    ]) {
      final output = sanitizedDiagnostic('[relay_media] receive $value');
      expect(output, isNot(contains('PRIVATE')));
      expect(output, isNot(contains('category=media_receive')));
    }
    expect(
      sanitizedDiagnostic(
        '[relay_media] receive stage=save event=failure elapsed_ms=1 type=PRIVATE',
      ),
      endsWith('kind=other'),
    );
  });

  test('HTTP codes and coarse progress exclude bodies and metadata', () {
    expect(
      sanitizedDiagnostic('[relay_media] receive decision=deferred'),
      'event=diagnostic category=media_receive decision=deferred',
    );
    expect(
      sanitizedDiagnostic('[relay_http] blob-fetch result status=500'),
      'event=diagnostic category=relay_download status=500',
    );
    expect(
      sanitizedDiagnostic(
        '[relay_media] receive progress percent=unknown elapsed_ms=1000',
      ),
      'event=diagnostic category=media_receive progress=unknown elapsed_ms=1000',
    );
    for (final message in [
      '[relay_http] blob-fetch result status=500 PRIVATE',
      '[relay_media] receive progress percent=PRIVATE elapsed_ms=1000',
      '[relay_media] receive progress percent=110 elapsed_ms=1000',
    ]) {
      expect(sanitizedDiagnostic(message), isNot(contains('PRIVATE')));
      expect(
        sanitizedDiagnostic(message),
        isNot(contains('category=media_receive')),
      );
    }
  });
}
