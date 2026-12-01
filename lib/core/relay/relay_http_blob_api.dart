// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'relay_http_message_api.dart';
import 'relay_http_server_pool.dart';
import 'relay_http_transport.dart';
import 'relay_http_types.dart';
import 'relay_models.dart';
import 'relay_replication_policy.dart';
import 'relay_transfer_status.dart';
import 'media_receive_diagnostics.dart';

class RelayHttpBlobApi {
  final RelayHttpServerPool serverPool;
  final RelayHttpTransport transport;
  final RelayHttpMessageApi messageApi;
  final void Function(String message) log;
  final Duration blobTimeout;
  final Duration blobChunkUploadTimeout;
  final int blobChunkSizeBytes;
  final int blobChunkUploadConcurrency;
  final int chunkedUploadThresholdBytes;

  const RelayHttpBlobApi({
    required this.serverPool,
    required this.transport,
    required this.messageApi,
    required this.log,
    required this.blobTimeout,
    required this.blobChunkUploadTimeout,
    required this.blobChunkSizeBytes,
    required this.blobChunkUploadConcurrency,
    required this.chunkedUploadThresholdBytes,
  });

  Future<void> storeBlob(
    RelayBlobUploadEnvelope envelope, {
    RelayUploadProgressCallback? onProgress,
  }) async {
    await storeBlobWithReceipt(envelope, onProgress: onProgress);
  }

  Future<RelayBlobStoreReceipt> storeBlobWithReceipt(
    RelayBlobUploadEnvelope envelope, {
    RelayUploadProgressCallback? onProgress,
  }) async {
    if (envelope.payload.length >= chunkedUploadThresholdBytes) {
      onProgress?.call(
        sentBytes: 0,
        totalBytes: envelope.payload.length,
        status: RelayTransferStatus.outgoingUploadingRelay,
      );
      final chunkedReceipt = await storeBlobChunked(
        envelope,
        onProgress: onProgress,
      );
      if (chunkedReceipt != null) {
        return chunkedReceipt;
      }
      log('blob-upload chunked unavailable, fallback to single upload');
    }
    onProgress?.call(
      sentBytes: 0,
      totalBytes: envelope.payload.length,
      status: RelayTransferStatus.outgoingUploadingRelay,
    );
    final receipt = await messageApi.postToQuorum(
      '/relay/blob/upload',
      envelope.toJson(),
      operationName: 'blob-upload',
      quorum: RelayReplicationPolicy.desiredSuccessfulReplicas,
      objectId: envelope.id,
    );
    onProgress?.call(
      sentBytes: envelope.payload.length,
      totalBytes: envelope.payload.length,
      status: RelayTransferStatus.outgoingFinalizing,
    );
    return RelayBlobStoreReceipt(
      blobId: envelope.id,
      relayServers: receipt.serverUrls,
    );
  }

  Future<RelayBlobStoreReceipt?> storeBlobChunked(
    RelayBlobUploadEnvelope envelope, {
    RelayUploadProgressCallback? onProgress,
  }) async {
    if (serverPool.isEmpty) {
      log('blob-upload chunked skip reason=no relay servers');
      throw RelayUnavailableException();
    }
    final totalBytes = envelope.payload.length;
    if (totalBytes == 0) {
      return null;
    }
    final totalChunks = (totalBytes / blobChunkSizeBytes).ceil();

    final targets = await serverPool.liveServers(
      limit: serverPool.maxActiveRelayPool,
    );
    if (targets.isEmpty) {
      log('blob-upload chunked skip reason=relay servers unavailable');
      throw RelayUnavailableException(
        details: RelayUnavailableException.unavailable,
      );
    }
    log(
      'blob-upload chunked start bytes=$totalBytes chunks=$totalChunks '
      'chunkSize=$blobChunkSizeBytes servers=${targets.length}',
    );
    var successfulServers = 0;
    final successfulRelayServers = <String>[];
    var unavailableServers = 0;
    var unsupportedServers = 0;
    void reportReplicatedProgress({
      required int sentBytes,
      required String status,
    }) {
      // UI progress represents the complete replication, rather than the
      // current replica. This prevents the indicator from restarting for
      // every relay while the same blob is replicated.
      final boundedBytes = sentBytes < 0
          ? 0
          : sentBytes > totalBytes
          ? totalBytes
          : sentBytes;
      final bytesBeforeFinalize =
          status == RelayTransferStatus.outgoingFinalizing &&
              boundedBytes == totalBytes
          ? totalBytes - 1
          : boundedBytes;
      final activeReplicaCount = targets.length - unavailableServers;
      onProgress?.call(
        sentBytes:
            (successfulServers * totalBytes + bytesBeforeFinalize) ~/
            activeReplicaCount,
        totalBytes: totalBytes,
        status: status,
      );
    }

    for (final server in targets) {
      var endpointMissing = false;
      try {
        log(
          'blob-upload chunked server=${server.toString()} '
          'bytes=$totalBytes chunks=$totalChunks',
        );
        var nextChunkIndex = 0;
        var completedChunks = 0;
        var completedBytes = 0;
        Object? firstError;

        Future<void> uploadWorker() async {
          while (!endpointMissing && firstError == null) {
            final chunkIndex = nextChunkIndex;
            nextChunkIndex += 1;
            if (chunkIndex >= totalChunks) {
              return;
            }

            final start = chunkIndex * blobChunkSizeBytes;
            final end = start + blobChunkSizeBytes > totalBytes
                ? totalBytes
                : start + blobChunkSizeBytes;
            final chunkBytes = envelope.payload.sublist(start, end);
            final chunkRequest = <String, dynamic>{
              'id': envelope.id,
              'from': envelope.from,
              'groupId': envelope.groupId,
              'fileName': envelope.fileName,
              'mimeType': envelope.mimeType,
              'ts': envelope.timestampMs,
              'ttl': envelope.ttlSeconds,
              'chunkIndex': chunkIndex,
              'totalChunks': totalChunks,
              'payload': base64Encode(chunkBytes),
            };
            final chunkResponse = await _postUploadPart(
              server.resolve('/relay/blob/upload/chunk'),
              body: jsonEncode(chunkRequest),
              stage: 'chunk',
              timeout: blobChunkUploadTimeout,
            );
            if (chunkResponse == null) {
              firstError ??= HttpException('blob chunk timeout');
              return;
            }
            if (chunkResponse.statusCode == 404) {
              endpointMissing = true;
              return;
            }
            if (chunkResponse.statusCode < 200 ||
                chunkResponse.statusCode >= 300) {
              firstError ??= HttpException(
                'blob chunk failed ${chunkResponse.statusCode}: ${chunkResponse.body}',
              );
              return;
            }

            completedChunks += 1;
            completedBytes += chunkBytes.length;
            reportReplicatedProgress(
              sentBytes: completedBytes,
              status: completedChunks == totalChunks
                  ? RelayTransferStatus.outgoingFinalizing
                  : RelayTransferStatus.outgoingUploadingRelay,
            );
            if (completedChunks == 1 ||
                completedChunks == totalChunks ||
                completedChunks % 5 == 0) {
              log(
                'blob-upload chunked progress server=${server.toString()} '
                'chunk=$completedChunks/$totalChunks '
                'sent=$completedBytes/$totalBytes',
              );
            }
          }
        }

        final workerCount = totalChunks < blobChunkUploadConcurrency
            ? totalChunks
            : blobChunkUploadConcurrency;
        await Future.wait(
          List<Future<void>>.generate(workerCount, (_) => uploadWorker()),
        );

        if (firstError != null) {
          serverPool.markUnhealthy(server, 'blob-upload chunk failed');
          throw firstError!;
        }
        if (endpointMissing) {
          unsupportedServers += 1;
          log('blob-upload chunk endpoint missing server=${server.toString()}');
          continue;
        }

        final completeRequest = <String, dynamic>{
          'id': envelope.id,
          'from': envelope.from,
          'groupId': envelope.groupId,
          'fileName': envelope.fileName,
          'mimeType': envelope.mimeType,
          'ts': envelope.timestampMs,
          'ttl': envelope.ttlSeconds,
          'totalChunks': totalChunks,
          'sig': base64Encode(envelope.signature),
          'signingPub': base64Encode(envelope.senderSigningPublicKey),
        };
        final completeResponse = await _postUploadPart(
          server.resolve('/relay/blob/upload/complete'),
          body: jsonEncode(completeRequest),
          stage: 'complete',
          timeout: blobTimeout,
        );
        if (completeResponse == null) {
          serverPool.markUnhealthy(server, 'blob-upload complete timeout');
          throw HttpException('blob complete timeout');
        }
        if (completeResponse.statusCode < 200 ||
            completeResponse.statusCode >= 300) {
          serverPool.markUnhealthy(
            server,
            'blob-upload complete ${completeResponse.statusCode}',
          );
          throw HttpException(
            'blob complete failed ${completeResponse.statusCode}: ${completeResponse.body}',
          );
        }
        serverPool.markHealthy(server);
        log(
          'blob-upload chunked ok server=${server.toString()} '
          'bytes=$totalBytes chunks=$totalChunks',
        );
        successfulServers += 1;
        successfulRelayServers.add(server.toString());
        final activeReplicaCount = targets.length - unavailableServers;
        onProgress?.call(
          sentBytes: successfulServers * totalBytes ~/ activeReplicaCount,
          totalBytes: totalBytes,
          status: successfulServers == activeReplicaCount
              ? RelayTransferStatus.outgoingFinalizing
              : RelayTransferStatus.outgoingUploadingRelay,
        );
      } on HttpException catch (e) {
        serverPool.markUnhealthy(server, 'blob-upload chunked http');
        unavailableServers += 1;
        log('blob-upload chunked failed server=${server.toString()} error=$e');
        continue;
      } catch (e) {
        serverPool.markUnhealthy(server, 'blob-upload chunked error');
        unavailableServers += 1;
        log('blob-upload chunked failed server=${server.toString()} error=$e');
        continue;
      }
    }
    final requiredSuccesses = RelayReplicationPolicy.requiredSuccessfulReplicas(
      targets.length,
    );
    if (successfulServers >= requiredSuccesses) {
      return RelayBlobStoreReceipt(
        blobId: envelope.id,
        relayServers: successfulRelayServers.toSet().toList(growable: false)
          ..sort(),
      );
    }
    log(
      'blob-upload chunked quorum failed success=$successfulServers/'
      '${targets.length} unavailable=$unavailableServers '
      'required=$requiredSuccesses',
    );
    // A transient/terminal chunk failure does not mean the API is missing.
    // Sending the entire base64 blob again can exceed the Relay body limit and
    // hide the original failure after the UI has already reached finalization.
    if (unsupportedServers == targets.length) return null;
    throw RelayWriteException(
      RelayWriteReceipt(
        objectId: envelope.id,
        attemptedRelayIds: targets.map((server) => server.toString()).toList()
          ..sort(),
        successfulRelayIds: successfulRelayServers..sort(),
        failedRelayReasons: {
          for (final server in targets)
            if (!successfulRelayServers.contains(server.toString()))
              server.toString(): 'chunked_upload_failed',
        },
        requiredSuccessCount: requiredSuccesses,
        quorumSatisfied: false,
        completedAt: DateTime.now().toUtc(),
      ),
    );
  }

  Future<http.Response?> _postUploadPart(
    Uri uri, {
    required String body,
    required String stage,
    required Duration timeout,
  }) async {
    final diagnostic = AppFileLogger.context;
    // Chunk writes are idempotent by upload key + chunk index. Retry only a
    // bounded transient failure; authentication/validation failures are final.
    for (var attempt = 0; attempt < 3; attempt++) {
      final watch = Stopwatch()..start();
      diagnostic.event(
        DiagnosticEventCode.relayAttempt,
        DiagnosticComponent.relay,
        DiagnosticStage.upload,
        DiagnosticResult.start,
        attempt: attempt + 1,
        endpointSlot: serverPool.diagnosticSlot(uri.resolve('/')),
      );
      final response = await transport.sendPost(
        uri,
        body: body,
        timeout: timeout,
        maxAttempts: 1,
      );
      final status = response?.statusCode ?? 0;
      if (status < 200 || status >= 300 || stage == 'complete') {
        log('blob-upload result stage=$stage status=$status');
      }
      final transient =
          status == 0 ||
          status == 408 ||
          status == 429 ||
          status == 500 ||
          status == 502 ||
          status == 503 ||
          status == 504;
      diagnostic.event(
        DiagnosticEventCode.relayAttempt,
        DiagnosticComponent.relay,
        DiagnosticStage.upload,
        status >= 200 && status < 300
            ? DiagnosticResult.success
            : DiagnosticResult.failed,
        reason: status == 0
            ? DiagnosticReason.transportUnavailable
            : status >= 200 && status < 300
            ? DiagnosticReason.none
            : status == 401 || status == 403
            ? DiagnosticReason.authenticationFailure
            : DiagnosticReason.httpFailure,
        attempt: attempt + 1,
        retryable: transient && attempt < 2,
        endpointSlot: serverPool.diagnosticSlot(uri.resolve('/')),
        elapsed: watch.elapsed,
        httpStatus: status,
      );
      if (!transient || attempt == 2) return response;
      await Future<void>.delayed(Duration(milliseconds: 100 * (attempt + 1)));
    }
    return null;
  }

  Future<RelayBlobDownload> fetchBlob(
    String blobId, {
    List<String>? relayServers,
    RelayDownloadProgressCallback? onProgress,
  }) => AppFileLogger.context.trace(
    DiagnosticEventCode.relayFetch,
    DiagnosticComponent.relay,
    DiagnosticStage.download,
    () async {
      final targeted = relayServers == null || relayServers.isEmpty
          ? const <Uri>[]
          : serverPool.resolveServers(relayServers);
      if (targeted.isEmpty && serverPool.isEmpty) {
        log('blob-fetch skip blobId=$blobId reason=no relay servers');
        throw RelayUnavailableException();
      }
      final attempted = <String>{};
      final errors = <String>[];
      final initialTargets = targeted.isNotEmpty
          ? targeted
          : await serverPool.liveServers(limit: serverPool.maxActiveRelayPool);
      if (initialTargets.isEmpty) {
        log('blob-fetch skip blobId=$blobId reason=relay servers unavailable');
        throw RelayUnavailableException(
          details: RelayUnavailableException.unavailable,
        );
      }
      final initialBatch = collectBlobFetchBatch(
        attempted,
        errors,
        await fetchBlobAcrossServers(
          initialTargets,
          blobId,
          onProgress: onProgress,
        ),
      );
      if (initialBatch.download != null) {
        return initialBatch.download!;
      }

      final initialNotFoundErrors = initialBatch.errors
          .where((error) => error.startsWith('blob-fetch 404'))
          .toList(growable: false);
      if (initialNotFoundErrors.isNotEmpty && !serverPool.isEmpty) {
        final fallbackTargets = serverPool
            .prioritizedServers(limit: serverPool.totalServers)
            .where((server) => !attempted.contains(server.toString()))
            .toList(growable: false);
        final fallbackBatch = collectBlobFetchBatch(
          attempted,
          errors,
          await fetchBlobAcrossServers(
            fallbackTargets,
            blobId,
            onProgress: onProgress,
          ),
        );
        if (fallbackBatch.download != null) {
          return fallbackBatch.download!;
        }
      }

      final notFoundErrors = errors
          .where((error) => error.startsWith('blob-fetch 404'))
          .toList(growable: false);
      if (notFoundErrors.isNotEmpty && notFoundErrors.length == errors.length) {
        log(
          'blob-fetch blobId=$blobId not-found attempted=${attempted.length}/${serverPool.totalServers}',
        );
        return RelayBlobDownload.notFound(blobId);
      }

      throw Exception('Relay blob-fetch failed: ${errors.join(' | ')}');
    },
    classify: (error) => error is RelayUnavailableException
        ? DiagnosticReason.relayUnavailable
        : classifyDiagnosticError(error),
    outcome: (blob) =>
        blob.isNotFound ? DiagnosticResult.deferred : DiagnosticResult.success,
    reason: (blob) =>
        blob.isNotFound ? DiagnosticReason.notFound : DiagnosticReason.none,
  );

  Future<List<RelayBlobFetchServerOutcome>> fetchBlobAcrossServers(
    List<Uri> servers,
    String blobId, {
    RelayDownloadProgressCallback? onProgress,
  }) {
    return Future.wait(
      servers.map(
        (server) async => RelayBlobFetchServerOutcome(
          server: server,
          outcome: await fetchBlobFromServer(
            server,
            blobId,
            onProgress: onProgress,
          ),
        ),
      ),
    );
  }

  RelayBlobFetchBatchOutcome collectBlobFetchBatch(
    Set<String> attempted,
    List<String> errors,
    List<RelayBlobFetchServerOutcome> outcomes,
  ) {
    if (outcomes.isEmpty) {
      return const RelayBlobFetchBatchOutcome();
    }
    final localErrors = <String>[];
    for (final result in outcomes) {
      attempted.add(result.server.toString());
      final download = result.outcome.download;
      if (download != null) {
        return RelayBlobFetchBatchOutcome(download: download);
      }
      if (result.outcome.error != null) {
        localErrors.add(result.outcome.error!);
        errors.add(result.outcome.error!);
      }
    }
    return RelayBlobFetchBatchOutcome(errors: localErrors);
  }

  Future<RelayBlobFetchOutcome> fetchBlobFromServer(
    Uri server,
    String blobId, {
    RelayDownloadProgressCallback? onProgress,
  }) async {
    final diagnostic = AppFileLogger.context;
    final watch = Stopwatch()..start();
    void record(
      DiagnosticResult result,
      DiagnosticReason reason, {
      int? status,
    }) => diagnostic.event(
      DiagnosticEventCode.relayAttempt,
      DiagnosticComponent.relay,
      DiagnosticStage.download,
      result,
      reason: reason,
      elapsed: watch.elapsed,
      endpointSlot: serverPool.diagnosticSlot(server),
      candidates: serverPool.totalServers,
      httpStatus: status,
    );
    record(DiagnosticResult.start, DiagnosticReason.none);
    final uri = server.resolve('/relay/blob/$blobId');
    try {
      final response = await traceMediaReceive(
        MediaReceiveStage.network,
        () => transport.sendGet(
          uri,
          onProgress: onProgress,
          timeout: blobTimeout,
        ),
      );
      log('blob-fetch result status=${response?.statusCode ?? 0}');
      if (response == null) {
        record(DiagnosticResult.failed, DiagnosticReason.transportUnavailable);
        serverPool.markUnhealthy(server, 'blob-fetch timeout');
        return const RelayBlobFetchOutcome(error: 'blob-fetch timeout');
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        record(
          DiagnosticResult.failed,
          response.statusCode == 404
              ? DiagnosticReason.notFound
              : response.statusCode == 401 || response.statusCode == 403
              ? DiagnosticReason.authenticationFailure
              : DiagnosticReason.httpFailure,
          status: response.statusCode,
        );
        if (response.statusCode != 404) {
          serverPool.markUnhealthy(server, 'blob-fetch ${response.statusCode}');
        }
        return RelayBlobFetchOutcome(
          error: 'blob-fetch ${response.statusCode}: ${response.body}',
        );
      }
      serverPool.markHealthy(server);
      final download = await traceMediaReceive(
        MediaReceiveStage.decode,
        () => _decodeBlobResponse(response.bodyBytes),
      );
      record(
        DiagnosticResult.success,
        DiagnosticReason.none,
        status: response.statusCode,
      );
      onProgress?.call(
        receivedBytes: download.payload.length,
        totalBytes: download.payload.length,
        status: RelayTransferStatus.incomingDownloadComplete,
      );
      return RelayBlobFetchOutcome(download: download);
    } on HttpException catch (e) {
      record(DiagnosticResult.failed, DiagnosticReason.httpFailure);
      serverPool.markUnhealthy(server, 'blob-fetch http');
      return RelayBlobFetchOutcome(error: 'blob-fetch http: $e');
    } catch (e) {
      record(DiagnosticResult.failed, classifyDiagnosticError(e));
      serverPool.markUnhealthy(server, 'blob-fetch error');
      return RelayBlobFetchOutcome(error: e.toString());
    }
  }
}

Future<RelayBlobDownload> _decodeBlobResponse(Uint8List bytes) async {
  // UTF-8 + JSON + base64 are all CPU work AFTER network progress reaches 100%.
  // Do the entire large response parse in one worker, without a UI-thread String.
  final input = TransferableTypedData.fromList([bytes]);
  final decoded = bytes.length < 256 * 1024
      ? _parseBlobResponse(input)
      : await Isolate.run(() => _parseBlobResponse(input));
  return RelayBlobDownload(
    id: decoded.id,
    fileName: decoded.name,
    mimeType: decoded.mime,
    sizeBytes: decoded.size,
    payload: decoded.payload.materialize().asUint8List(),
  );
}

({
  String id,
  String name,
  String? mime,
  int size,
  TransferableTypedData payload,
})
_parseBlobResponse(TransferableTypedData input) {
  final decoded = jsonDecode(utf8.decode(input.materialize().asUint8List()));
  if (decoded is! Map<String, dynamic> ||
      decoded['id'] is! String ||
      decoded['fileName'] is! String ||
      decoded['payload'] is! String) {
    throw const FormatException('Invalid relay blob fields');
  }
  final bytes = base64Decode(decoded['payload'] as String);
  return (
    id: decoded['id'] as String,
    name: decoded['fileName'] as String,
    mime: decoded['mimeType'] is String ? decoded['mimeType'] as String : null,
    size: decoded['sizeBytes'] is int
        ? decoded['sizeBytes'] as int
        : bytes.length,
    payload: TransferableTypedData.fromList([bytes]),
  );
}
