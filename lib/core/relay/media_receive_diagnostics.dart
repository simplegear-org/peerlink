// SPDX-License-Identifier: MPL-2.0
import 'dart:async';

import '../runtime/app_file_logger.dart';
import '../runtime/diagnostic_privacy.dart';
import '../runtime/structured_diagnostic.dart';

enum MediaReceiveStage {
  localRead,
  download,
  network,
  decode,
  decrypt,
  save,
  stageUpdate,
  messageUpdate,
}

void _emit(String message) => AppFileLogger.log(message, diagnostic: true);

/// Observes an existing future; never changes its value, error or retry policy.
Future<T> traceMediaReceive<T>(
  MediaReceiveStage stage,
  FutureOr<T> Function() operation, {
  void Function(String)? emit,
}) async {
  if (emit == null) {
    return AppFileLogger.context.trace(
      switch (stage) {
        MediaReceiveStage.decrypt => DiagnosticEventCode.messageDecrypt,
        MediaReceiveStage.save ||
        MediaReceiveStage.stageUpdate ||
        MediaReceiveStage.messageUpdate =>
          DiagnosticEventCode.chatDurableCommit,
        _ => DiagnosticEventCode.mediaDownload,
      },
      DiagnosticComponent.media,
      switch (stage) {
        MediaReceiveStage.localRead => DiagnosticStage.read,
        MediaReceiveStage.download ||
        MediaReceiveStage.network => DiagnosticStage.download,
        MediaReceiveStage.decode => DiagnosticStage.validation,
        MediaReceiveStage.decrypt => DiagnosticStage.decrypt,
        MediaReceiveStage.save => DiagnosticStage.persist,
        _ => DiagnosticStage.chatCommit,
      },
      operation,
    );
  }
  final sink = emit;
  final watch = Stopwatch()..start();
  void record(String event, String type) => sink(
    '[relay_media] receive stage=${stage.name} event=$event '
    'elapsed_ms=${watch.elapsedMilliseconds.clamp(0, 99999999)} type=$type',
  );
  record('start', 'none');
  try {
    final value = await operation();
    record('success', 'none');
    return value;
  } catch (error) {
    record('failure', mediaFailureDiagnosticType(error));
    rethrow;
  } finally {
    watch.stop();
  }
}

/// Request-local counters only; no timer, identifier, payload size or global state.
class MediaDownloadProgressDiagnostics {
  final Stopwatch _watch = Stopwatch()..start();
  int _lastAt = -1000;
  int _lastBucket = -2;

  void report(int received, int total) {
    final now = _watch.elapsedMilliseconds;
    final bucket = total <= 0
        ? -1
        : ((received * 10 ~/ total).clamp(0, 10) * 10);
    if (now - _lastAt < 1000 ||
        (bucket == _lastBucket && now - _lastAt < 10000)) {
      return;
    }
    _lastAt = now;
    _lastBucket = bucket;
    _emit(
      '[relay_media] receive progress percent=${bucket < 0 ? 'unknown' : bucket} '
      'elapsed_ms=${now.clamp(0, 99999999)}',
    );
  }
}
