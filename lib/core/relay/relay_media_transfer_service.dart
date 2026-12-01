// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:typed_data';

import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import '../runtime/storage_service.dart';
import 'relay_models.dart';
import 'relay_transfer_status.dart';
import 'media_receive_diagnostics.dart';

typedef RelayMediaDownloadProgressCallback =
    void Function({
      required int receivedBytes,
      required int totalBytes,
      required String status,
    });

typedef RelayMediaUploadProgressCallback =
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    });

typedef RelayMediaDownloadOperation =
    Future<RelayBlobDownload> Function(
      RelayMediaDownloadProgressCallback onProgress,
    );

typedef RelayMediaUploadOperation =
    Future<String> Function(RelayMediaUploadProgressCallback onProgress);

typedef RelayMediaRestoreStageCallback =
    FutureOr<void> Function({
      required int? transferredBytes,
      required double? sendProgress,
      required String transferStatus,
    });

typedef RelayMediaSaveBytes =
    Future<String> Function({
      required String fileName,
      required Uint8List bytes,
    });

typedef RelayMediaPayloadTransform =
    Future<Uint8List> Function(RelayBlobDownload blob);

enum RelayMediaRestoreStatus { saved, notFound, failed }

class RelayMediaRestoreFailureKind {
  static const String downloadFailed = 'download_failed';
  static const String decryptFailed = 'decrypt_failed';
  static const String saveFailed = 'save_failed';
  static const String notFound = 'not_found';
  static const String unavailable = 'unavailable';
}

class RelayRetryMessage {
  final bool incoming;
  final bool isFile;
  final String? localFilePath;
  final String? transferId;

  const RelayRetryMessage({
    required this.incoming,
    required this.isFile,
    required this.localFilePath,
    required this.transferId,
  });
}

class RelayMediaRestoreResult {
  final RelayMediaRestoreStatus status;
  final String? path;
  final Object? error;
  final StackTrace? stackTrace;
  final String? failureKind;

  const RelayMediaRestoreResult._({
    required this.status,
    this.path,
    this.error,
    this.stackTrace,
    this.failureKind,
  });

  factory RelayMediaRestoreResult.saved(String path) {
    return RelayMediaRestoreResult._(
      status: RelayMediaRestoreStatus.saved,
      path: path,
    );
  }

  factory RelayMediaRestoreResult.notFound(String blobId) {
    return RelayMediaRestoreResult._(
      status: RelayMediaRestoreStatus.notFound,
      error: StateError('Relay blob not found: $blobId'),
      failureKind: RelayMediaRestoreFailureKind.notFound,
    );
  }

  factory RelayMediaRestoreResult.failed(
    Object error, [
    StackTrace? stackTrace,
    String? failureKind,
  ]) {
    return RelayMediaRestoreResult._(
      status: RelayMediaRestoreStatus.failed,
      error: error,
      stackTrace: stackTrace,
      failureKind: failureKind,
    );
  }

  bool get isSaved => status == RelayMediaRestoreStatus.saved;
  bool get isNotFound => status == RelayMediaRestoreStatus.notFound;
  bool get isRelayUnavailable => error is RelayUnavailableException;
  String get errorKind {
    if (isNotFound) {
      return RelayMediaRestoreFailureKind.notFound;
    }
    if (isRelayUnavailable) {
      return RelayMediaRestoreFailureKind.unavailable;
    }
    return failureKind ?? RelayMediaRestoreFailureKind.downloadFailed;
  }
}

class RelayMediaUploadResult {
  final String? blobId;
  final Object? error;
  final StackTrace? stackTrace;

  const RelayMediaUploadResult._({this.blobId, this.error, this.stackTrace});

  factory RelayMediaUploadResult.uploaded(String blobId) {
    return RelayMediaUploadResult._(blobId: blobId);
  }

  factory RelayMediaUploadResult.failed(
    Object error, [
    StackTrace? stackTrace,
  ]) {
    return RelayMediaUploadResult._(error: error, stackTrace: stackTrace);
  }

  bool get isUploaded => blobId != null && blobId!.isNotEmpty;
  bool get isRelayUnavailable => error is RelayUnavailableException;
}

class RelayMediaTransferService {
  static const String incomingFetchStatus =
      RelayTransferStatus.incomingRelayFetching;
  static const String incomingRetryStatus =
      RelayTransferStatus.incomingRetrying;
  static const String incomingDownloadStatus =
      RelayTransferStatus.incomingDownloading;
  static const String incomingDeferredStatus =
      RelayTransferStatus.incomingDeferred;
  static const String incomingCompleteStatus =
      RelayTransferStatus.incomingDownloadComplete;
  static const String incomingDecryptStatus =
      RelayTransferStatus.incomingDecrypting;
  static const String incomingSaveStatus = RelayTransferStatus.incomingSaving;
  static const String incomingRelayNotConfiguredStatus =
      RelayTransferStatus.relayNotConfigured;
  static const String incomingErrorStatus =
      RelayTransferStatus.incomingDownloadFailed;
  static const String incomingDecryptErrorStatus =
      RelayTransferStatus.incomingDecryptFailed;
  static const String incomingSaveErrorStatus =
      RelayTransferStatus.incomingSaveFailed;
  static const String incomingMessageUpdateErrorStatus =
      RelayTransferStatus.incomingMessageUpdateFailed;
  static const String incomingRelayUnavailableStatus =
      RelayTransferStatus.relayUnavailable;

  const RelayMediaTransferService();

  static String mediaKey(String peerId, String messageId) =>
      '$peerId::$messageId';

  Future<RelayMediaUploadResult> uploadBlob({
    required String peerId,
    required String messageId,
    required RelayMediaUploadOperation upload,
    required RelayMediaUploadProgressCallback onProgress,
  }) async {
    try {
      final blobId = await upload(({
        required int sentBytes,
        required int totalBytes,
        required String status,
      }) {
        try {
          onProgress(
            sentBytes: sentBytes,
            totalBytes: totalBytes,
            status: status,
          );
        } catch (error) {
          _log(
            'upload progress failed peer=$peerId messageId=$messageId '
            'error=$error',
          );
        }
      });
      if (blobId.isEmpty) {
        return RelayMediaUploadResult.failed(
          StateError('Relay blob upload returned empty blobId'),
        );
      }
      return RelayMediaUploadResult.uploaded(blobId);
    } catch (error, stackTrace) {
      _log('upload failed peer=$peerId messageId=$messageId error=$error');
      return RelayMediaUploadResult.failed(error, stackTrace);
    }
  }

  Future<RelayMediaRestoreResult> restoreIncomingMedia({
    required String peerId,
    required String messageId,
    required String blobId,
    required String? fileName,
    required RelayMediaDownloadOperation downloadBlob,
    required RelayMediaSaveBytes saveBytes,
    required RelayMediaDownloadProgressCallback onProgress,
    required RelayMediaRestoreStageCallback onStage,
    String? transferId,
    RelayMediaPayloadTransform? transformPayload,
    String? transformStatus,
    int attempts = 2,
    Duration retryDelay = const Duration(milliseconds: 500),
  }) => AppFileLogger.context.trace(
    DiagnosticEventCode.mediaDownload,
    DiagnosticComponent.media,
    DiagnosticStage.operation,
    () async {
      final startedAt = DateTime.now();
      _log(
        'relay-download-start peer=$peerId messageId=$messageId blobId=$blobId '
        'metadata=redacted attempts=$attempts '
        'transferId=${transferId ?? '-'} transform=${transformPayload != null}',
      );
      await _safeStage(
        peerId: peerId,
        messageId: messageId,
        onStage: onStage,
        transferredBytes: 0,
        sendProgress: null,
        transferStatus: incomingFetchStatus,
      );

      final retryResult = await _downloadBlobWithRetry(
        peerId: peerId,
        messageId: messageId,
        blobId: blobId,
        attempts: attempts,
        retryDelay: retryDelay,
        operation: downloadBlob,
        onProgress: onProgress,
        fileName: fileName,
        transferId: transferId,
      );
      final blob = retryResult.download;
      if (blob == null) {
        final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
        _log(
          'relay-download-failed peer=$peerId messageId=$messageId '
          'blobId=$blobId elapsedMs=$elapsedMs error=${retryResult.error}',
        );
        return RelayMediaRestoreResult.failed(
          retryResult.error ?? StateError('Relay blob download failed'),
          retryResult.stackTrace,
          RelayMediaRestoreFailureKind.downloadFailed,
        );
      }
      if (blob.isNotFound) {
        final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
        _log(
          'restore not-found peer=$peerId messageId=$messageId '
          'blobId=$blobId elapsedMs=$elapsedMs',
        );
        return RelayMediaRestoreResult.notFound(blobId);
      }
      _log(
        'relay-download-complete peer=$peerId messageId=$messageId '
        'blobId=$blobId bytes=${blob.payload.length} elapsedMs='
        '${DateTime.now().difference(startedAt).inMilliseconds}',
      );

      Uint8List bytes;
      try {
        if (transformPayload != null) {
          _log(
            'decrypt-start peer=$peerId messageId=$messageId blobId=$blobId '
            'bytes=${blob.payload.length}',
          );
          await _safeStage(
            peerId: peerId,
            messageId: messageId,
            onStage: onStage,
            transferredBytes: blob.sizeBytes,
            sendProgress: 0.85,
            transferStatus: transformStatus ?? incomingDecryptStatus,
          );
          bytes = await traceMediaReceive(
            MediaReceiveStage.decrypt,
            () => transformPayload(blob),
          );
          _log(
            'decrypt-success peer=$peerId messageId=$messageId '
            'blobId=$blobId bytes=${bytes.length} elapsedMs='
            '${DateTime.now().difference(startedAt).inMilliseconds}',
          );
        } else {
          bytes = blob.payload;
        }
      } catch (error, stackTrace) {
        final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
        _log(
          'decrypt-failed peer=$peerId messageId=$messageId '
          'blobId=$blobId elapsedMs=$elapsedMs exception=$error '
          'stackTrace=$stackTrace',
        );
        return RelayMediaRestoreResult.failed(
          error,
          stackTrace,
          RelayMediaRestoreFailureKind.decryptFailed,
        );
      }

      _log(
        'save-start peer=$peerId messageId=$messageId blobId=$blobId '
        'metadata=redacted bytes=${bytes.length}',
      );
      await _safeStage(
        peerId: peerId,
        messageId: messageId,
        onStage: onStage,
        transferredBytes: bytes.length,
        sendProgress: 0.95,
        transferStatus: incomingSaveStatus,
      );

      try {
        final path = await traceMediaReceive(
          MediaReceiveStage.save,
          () => saveBytes(fileName: fileName ?? blob.fileName, bytes: bytes),
        );
        if (path.isEmpty) {
          final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
          _log(
            'save-failed peer=$peerId messageId=$messageId '
            'blobId=$blobId elapsedMs=$elapsedMs error=empty-path',
          );
          return RelayMediaRestoreResult.failed(
            StateError('Relay media save returned empty path'),
            null,
            RelayMediaRestoreFailureKind.saveFailed,
          );
        }
        final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
        _log(
          'save-success peer=$peerId messageId=$messageId blobId=$blobId '
          'bytes=${bytes.length} path=$path elapsedMs=$elapsedMs',
        );
        return RelayMediaRestoreResult.saved(path);
      } catch (error, stackTrace) {
        final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
        _log(
          'save-failed peer=$peerId messageId=$messageId '
          'blobId=$blobId elapsedMs=$elapsedMs exception=$error '
          'stackTrace=$stackTrace',
        );
        return RelayMediaRestoreResult.failed(
          error,
          stackTrace,
          RelayMediaRestoreFailureKind.saveFailed,
        );
      }
    },
    outcome: (result) => result.status == RelayMediaRestoreStatus.saved
        ? DiagnosticResult.success
        : result.isRelayUnavailable
        ? DiagnosticResult.deferred
        : DiagnosticResult.failed,
    reason: (result) => result.status == RelayMediaRestoreStatus.saved
        ? DiagnosticReason.none
        : result.status == RelayMediaRestoreStatus.notFound
        ? DiagnosticReason.notFound
        : result.isRelayUnavailable
        ? DiagnosticReason.relayUnavailable
        : result.error != null
        ? classifyDiagnosticError(result.error!)
        : DiagnosticReason.emptyResult,
  );

  Future<_RelayBlobDownloadRetryResult> _downloadBlobWithRetry({
    required String peerId,
    required String messageId,
    required String blobId,
    required int attempts,
    required Duration retryDelay,
    required RelayMediaDownloadOperation operation,
    required RelayMediaDownloadProgressCallback onProgress,
    required String? fileName,
    required String? transferId,
  }) async {
    assert(attempts > 0);
    Object? lastError;
    StackTrace? lastStackTrace;

    for (var attempt = 0; attempt < attempts; attempt++) {
      AppFileLogger.context.event(
        DiagnosticEventCode.mediaDownload,
        DiagnosticComponent.media,
        DiagnosticStage.download,
        DiagnosticResult.start,
        attempt: attempt + 1,
      );
      final progressDiagnostics = MediaDownloadProgressDiagnostics();
      var lastLoggedPercent = -1;
      var lastLoggedBytes = -1;
      _log(
        'relay-download-start peer=$peerId messageId=$messageId '
        'blobId=$blobId attempt=${attempt + 1}/$attempts',
      );
      void progressCallback({
        required int receivedBytes,
        required int totalBytes,
        required String status,
      }) {
        progressDiagnostics.report(receivedBytes, totalBytes);
        final percent = totalBytes > 0
            ? ((receivedBytes * 100) ~/ totalBytes).clamp(0, 100)
            : -1;
        final shouldLogProgress = percent >= 0
            ? percent != lastLoggedPercent
            : lastLoggedBytes < 0 || receivedBytes - lastLoggedBytes >= 262144;
        if (shouldLogProgress) {
          lastLoggedPercent = percent;
          lastLoggedBytes = receivedBytes;
          _log(
            'relay-download-progress peer=$peerId messageId=$messageId '
            'blobId=$blobId transferId=${transferId ?? '-'} '
            'metadata=redacted bytes=$receivedBytes/$totalBytes '
            'percent=${percent >= 0 ? percent : '-'} '
            'transferStatus=$status attempt=${attempt + 1}/$attempts',
          );
        }
        try {
          onProgress(
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            status: status,
          );
        } catch (error) {
          _log(
            'download progress failed peer=$peerId messageId=$messageId '
            'blobId=$blobId error=$error',
          );
        }
      }

      Future<RelayBlobDownload> attemptFuture;
      try {
        attemptFuture = traceMediaReceive(
          MediaReceiveStage.download,
          () => operation(progressCallback),
        );
      } catch (error, stackTrace) {
        attemptFuture = Future<RelayBlobDownload>.error(error, stackTrace);
      }
      final result = await attemptFuture.then<_RelayBlobDownloadAttemptResult>(
        (download) => _RelayBlobDownloadAttemptResult(download: download),
        onError: (Object error, StackTrace stackTrace) {
          return _RelayBlobDownloadAttemptResult(
            error: error,
            stackTrace: stackTrace,
          );
        },
      );

      final download = result.download;
      if (download != null) {
        _log(
          'download attempt complete peer=$peerId messageId=$messageId '
          'blobId=$blobId attempt=${attempt + 1}/$attempts '
          'bytes=${download.payload.length} notFound=${download.isNotFound}',
        );
        return _RelayBlobDownloadRetryResult(download: download);
      }

      lastError = result.error;
      lastStackTrace = result.stackTrace;
      AppFileLogger.context.event(
        DiagnosticEventCode.mediaDownload,
        DiagnosticComponent.media,
        DiagnosticStage.download,
        DiagnosticResult.failed,
        attempt: attempt + 1,
        retryable: attempt + 1 < attempts,
        reason: lastError is RelayUnavailableException
            ? DiagnosticReason.relayUnavailable
            : lastError != null
            ? classifyDiagnosticError(lastError)
            : DiagnosticReason.emptyResult,
      );
      _log(
        'relay-download-failed peer=$peerId messageId=$messageId '
        'blobId=$blobId attempt=${attempt + 1}/$attempts error=$lastError',
      );
      if (attempt + 1 < attempts) {
        await Future<void>.delayed(retryDelay);
      }
    }

    return _RelayBlobDownloadRetryResult(
      error:
          lastError ?? StateError('blob-fetch failed for $attempts attempts'),
      stackTrace: lastStackTrace,
    );
  }

  Future<void> _safeStage({
    required String peerId,
    required String messageId,
    required RelayMediaRestoreStageCallback onStage,
    required int? transferredBytes,
    required double? sendProgress,
    required String transferStatus,
  }) async {
    _log(
      'message-replace-start peer=$peerId messageId=$messageId '
      'transferStatus=$transferStatus transferredBytes=$transferredBytes '
      'sendProgress=$sendProgress',
    );
    try {
      await traceMediaReceive(
        MediaReceiveStage.stageUpdate,
        () => onStage(
          transferredBytes: transferredBytes,
          sendProgress: sendProgress,
          transferStatus: transferStatus,
        ),
      );
      _log(
        'message-replace-success peer=$peerId messageId=$messageId '
        'transferStatus=$transferStatus transferredBytes=$transferredBytes '
        'sendProgress=$sendProgress',
      );
    } catch (error, stackTrace) {
      _log(
        'message-replace-failed peer=$peerId messageId=$messageId '
        'transferStatus=$transferStatus transferredBytes=$transferredBytes '
        'sendProgress=$sendProgress exception=$error stackTrace=$stackTrace',
      );
    }
  }

  void _log(String message) {
    AppFileLogger.log('[relay_media] $message', diagnostic: true);
  }
}

class _RelayBlobDownloadRetryResult {
  final RelayBlobDownload? download;
  final Object? error;
  final StackTrace? stackTrace;

  const _RelayBlobDownloadRetryResult({
    this.download,
    this.error,
    this.stackTrace,
  });
}

class _RelayBlobDownloadAttemptResult {
  final RelayBlobDownload? download;
  final Object? error;
  final StackTrace? stackTrace;

  const _RelayBlobDownloadAttemptResult({
    this.download,
    this.error,
    this.stackTrace,
  });
}

class RelayMediaRetryCoordinator {
  static const int maxAttempts = 3;
  static const Duration retryDelay = Duration(seconds: 4);
  static const String stateKey = 'incoming_relay_media_retry_v1';

  final ApplicationStateBox settingsBox;
  final Map<String, Timer> _timers = <String, Timer>{};

  RelayMediaRetryCoordinator({required this.settingsBox});

  static String mediaKey(String peerId, String messageId) =>
      RelayMediaTransferService.mediaKey(peerId, messageId);

  void cancelTimerForKey(String key) {
    final timer = _timers.remove(key);
    timer?.cancel();
  }

  Future<void> clear(String peerId, String messageId) async {
    final key = mediaKey(peerId, messageId);
    cancelTimerForKey(key);
    await clearState(key);
  }

  int attemptsForKey(String key) {
    final value = _states()[key]?['attempts'];
    return value is int ? value : 0;
  }

  bool isDue(String key) {
    final state = _states()[key];
    final lastErrorKind = state?['lastErrorKind'];
    if (attemptsForKey(key) >= maxAttempts && lastErrorKind != 'unavailable') {
      return false;
    }
    final nextRetryAtMs = _nextRetryAtMsForKey(key);
    if (nextRetryAtMs == null) {
      return true;
    }
    return DateTime.now().millisecondsSinceEpoch >= nextRetryAtMs;
  }

  bool isDeferred(String key) => _states()[key]?['deferred'] == true;

  /// Existing encrypted settings journal; no separate media download journal.
  Iterable<({String peerId, String messageId})> deferredEntries(
    int limit,
  ) sync* {
    var count = 0;
    for (final state in _states().values) {
      if (state['deferred'] != true) continue;
      final peer = state['peerId'];
      final message = state['messageId'];
      if (peer is! String || message is! String) continue;
      if (count++ >= limit) return;
      yield (peerId: peer, messageId: message);
    }
  }

  Future<void> defer({
    required String peerId,
    required String messageId,
  }) async {
    final key = mediaKey(peerId, messageId);
    final states = _states();
    states[key] = <String, dynamic>{
      'peerId': peerId,
      'messageId': messageId,
      'deferred': true,
      'deferredAtMs': DateTime.now().millisecondsSinceEpoch,
    };
    await _saveStates(states);
  }

  Future<bool> recordFailure({
    required String peerId,
    required String messageId,
    required String errorKind,
  }) async {
    final key = mediaKey(peerId, messageId);
    final states = _states();
    final current = states[key] ?? <String, dynamic>{};
    final previousAttempts = current['attempts'];
    final isRelayUnavailable =
        errorKind == RelayMediaRestoreFailureKind.unavailable;
    final isDownloadFailure =
        errorKind == RelayMediaRestoreFailureKind.downloadFailed;
    final attempts = errorKind == RelayMediaRestoreFailureKind.notFound
        ? maxAttempts
        : (previousAttempts is int ? previousAttempts : 0) + 1;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final backoffMs = retryDelay.inMilliseconds * attempts;
    final canRetry =
        (isDownloadFailure || isRelayUnavailable) &&
        (attempts < maxAttempts || isRelayUnavailable);
    states[key] = <String, dynamic>{
      'peerId': peerId,
      'messageId': messageId,
      'attempts': attempts,
      'lastAttemptAtMs': nowMs,
      'nextRetryAtMs': canRetry ? nowMs + backoffMs : 0,
      'lastErrorKind': errorKind,
    };
    await _saveStates(states);
    return canRetry;
  }

  void scheduleRetry({
    required String peerId,
    required String messageId,
    required Future<RelayRetryMessage?> Function(
      String peerId,
      String messageId,
    )
    findMessage,
    required Future<void> Function(String peerId, String messageId)
    markRetrying,
    required void Function(
      String peerId,
      String messageId, {
      required bool isGroup,
    })
    restoreInBackground,
  }) {
    final key = mediaKey(peerId, messageId);
    if (_timers.containsKey(key)) {
      return;
    }
    final states = _states();
    final state = states[key];
    if (attemptsForKey(key) >= maxAttempts &&
        state?['lastErrorKind'] != 'unavailable') {
      return;
    }
    final nextRetryAtMs = _nextRetryAtMsForKey(key);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final delayMs = nextRetryAtMs == null
        ? retryDelay.inMilliseconds
        : (nextRetryAtMs - nowMs).clamp(0, 1 << 31).toInt();
    _timers[key] = Timer(Duration(milliseconds: delayMs), () async {
      _timers.remove(key);
      final message = await findMessage(peerId, messageId);
      if (message == null ||
          !message.incoming ||
          !message.isFile ||
          (message.localFilePath?.isNotEmpty ?? false)) {
        await clear(peerId, messageId);
        return;
      }
      try {
        await markRetrying(peerId, messageId);
        final transferId = (message.transferId ?? '').trim();
        if (transferId.startsWith('dirblob:')) {
          restoreInBackground(peerId, messageId, isGroup: false);
        } else if (transferId.startsWith('grpblob:')) {
          restoreInBackground(peerId, messageId, isGroup: true);
        }
      } catch (error) {
        AppFileLogger.log(
          '[relay_media_retry] retry start failed peer=$peerId '
          'messageId=$messageId error=$error',
        );
      }
    });
  }

  Future<void> clearState(String key) async {
    final states = _states();
    if (states.remove(key) == null) {
      return;
    }
    await _saveStates(states);
  }

  void dispose() {
    final timers = List<Timer>.from(_timers.values);
    for (final timer in timers) {
      timer.cancel();
    }
    _timers.clear();
  }

  Map<String, Map<String, dynamic>> _states() {
    final raw = settingsBox.get(stateKey);
    if (raw is! Map) {
      return <String, Map<String, dynamic>>{};
    }
    final result = <String, Map<String, dynamic>>{};
    raw.forEach((key, value) {
      if (key is String && value is Map) {
        result[key] = Map<String, dynamic>.from(value);
      }
    });
    return result;
  }

  Future<void> _saveStates(Map<String, Map<String, dynamic>> states) async {
    await settingsBox.put(stateKey, states);
  }

  int? _nextRetryAtMsForKey(String key) {
    final value = _states()[key]?['nextRetryAtMs'];
    return value is int && value > 0 ? value : null;
  }
}
