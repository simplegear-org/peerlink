// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:typed_data';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import '../messaging/inbound_execution.dart';
import '../runtime/structured_diagnostic.dart';
import 'relay_http_transport.dart';
import 'relay_http_types.dart';
import 'relay_blob_stream_decoder.dart';

/// Request-local view of the existing transport. Shared routing/health remains
/// at HttpRelayClient. Abort only this request, never close the shared client.
class BoundedRelayHttpTransport extends RelayHttpTransport {
  BoundedRelayHttpTransport({
    required RelayHttpTransport parent,
    required this.execution,
    this.endpointSlot,
  }) : super(httpClient: parent.httpClient, log: (_) {});
  final InboundExecution execution;
  final int? Function(Uri)? endpointSlot;

  /// Existing JSON/base64 wire format, streamed into a ciphertext-only lease.
  /// No Range header: the deployed server exposes only full-object GET.
  Future<int> downloadBlob(
    Uri uri,
    String blobId,
    String destination,
    int maxBytes, {
    InboundCancellation? requestCancellation,
  }) async {
    execution.check(network: true);
    final cancellation = requestCancellation ?? InboundCancellation();
    final removeListener = execution.cancellation.listen(cancellation.cancel);
    final requestExecution = InboundExecution(
      deadline: DateTime.now().add(
        execution.remaining + execution.limits.finishReserve,
      ),
      cancellation: cancellation,
      limits: execution.limits,
    );
    final owned = httpClient == null
        ? IOClient(createRawHttpClientForUri(uri, timeout: execution.remaining))
        : null;
    final client = httpClient ?? owned!;
    final abort = Completer<void>();
    StreamIterator<List<int>>? iterator;
    RandomAccessFile? output;
    try {
      final request =
          http.AbortableRequest('GET', uri, abortTrigger: abort.future)
            ..followRedirects = false
            ..persistentConnection = false
            ..headers['accept'] = 'application/json';
      final response = await requestExecution.wait(
        () => client.send(request).timeout(const Duration(seconds: 2)),
        network: true,
      );
      if (response.statusCode != 200) throw HttpException('Blob unavailable');
      final length = response.contentLength;
      final bodyLimit = ((maxBytes + 2) ~/ 3) * 4 + 16384;
      if (length != null &&
          (length < 0 ||
              length > bodyLimit ||
              length > execution.limits.maxBytes - execution.receivedBytes)) {
        throw const InboundStopped(InboundRunStatus.partial);
      }
      output = await File(destination).open(mode: FileMode.write);
      final decoder = RelayBlobStreamDecoder(output, maxBytes);
      iterator = StreamIterator(response.stream);
      var received = 0;
      while (await requestExecution.wait(
        () => iterator!.moveNext().timeout(const Duration(seconds: 2)),
      )) {
        final chunk = iterator.current;
        execution.receiveBytes(chunk.length);
        received += chunk.length;
        if (received > bodyLimit || (length != null && received > length)) {
          throw const FormatException('Invalid blob length');
        }
        for (var offset = 0; offset < chunk.length; offset += 16384) {
          execution.check();
          final end = offset + 16384 < chunk.length
              ? offset + 16384
              : chunk.length;
          await decoder.add(
            Uint8List.sublistView(
              Uint8List.fromList(chunk.sublist(offset, end)),
            ),
          );
        }
      }
      if (length != null && received != length) {
        throw const FormatException('Truncated blob response');
      }
      execution.check();
      return await decoder.finish(blobId);
    } finally {
      removeListener();
      if (!abort.isCompleted) abort.complete();
      owned?.close();
      await iterator?.cancel();
      await output?.close();
    }
  }

  @override
  Future<http.Response?> sendGet(
    Uri uri, {
    RelayDownloadProgressCallback? onProgress,
    required Duration timeout,
  }) => _send('GET', uri, timeout: timeout);

  @override
  Future<http.Response?> sendPost(
    Uri uri, {
    required String body,
    required Duration timeout,
    int maxAttempts = 3,
  }) => _send('POST', uri, body: body, timeout: timeout);

  Future<http.Response> _send(
    String method,
    Uri uri, {
    String? body,
    required Duration timeout,
  }) async {
    execution.check(network: true);
    final owned = httpClient == null
        ? IOClient(createRawHttpClientForUri(uri, timeout: execution.remaining))
        : null;
    final client = httpClient ?? owned!;
    final abort = Completer<void>();
    // One stalled replica must not consume the entire NSE lifetime. A local
    // timeout aborts only this request; the shared execution remains available
    // to healthy replicas. Keep the existing absolute execution deadline too.
    final maximum = timeout < const Duration(seconds: 2)
        ? timeout
        : const Duration(seconds: 2);
    final requestBudget = execution.networkTimeout(maximum);
    final started = Stopwatch()..start();
    final checkpoint = uri.path == '/health'
        ? DiagnosticCheckpoint.relayHealthProbe
        : DiagnosticCheckpoint.relayHttpRequest;
    void record(
      DiagnosticResult result,
      DiagnosticReason reason, {
      int? status,
    }) {
      execution.diagnostic.event(
        DiagnosticEventCode.relayAttempt,
        DiagnosticComponent.relay,
        DiagnosticStage.transport,
        result,
        reason: reason,
        checkpoint: checkpoint,
        endpointSlot: endpointSlot?.call(uri),
        elapsed: started.elapsed,
        httpStatus: status,
        retryable: result == DiagnosticResult.failed,
      );
    }

    record(DiagnosticResult.start, DiagnosticReason.none);
    var timedOut = false;
    final timer = Timer(requestBudget, () {
      timedOut = true;
      if (execution.isNse) execution.diagnose(InboundDiagnostic.relayTimeout);
      if (!abort.isCompleted) abort.complete();
    });
    StreamIterator<List<int>>? iterator;
    try {
      final request =
          http.AbortableRequest(method, uri, abortTrigger: abort.future)
            ..followRedirects = false
            ..persistentConnection = false
            ..headers['accept'] = 'application/json';
      if (body != null) {
        request.headers['content-type'] = 'application/json';
        request.body = body;
      }
      final response = await execution.wait(
        () => client.send(request).timeout(requestBudget),
        network: true,
      );
      // Reject advertised excess before allocating or decoding response bodies.
      final length = response.contentLength;
      if (length != null &&
          length > execution.limits.maxBytes - execution.receivedBytes) {
        execution.stop(InboundRunStatus.partial);
        throw const InboundStopped(InboundRunStatus.partial);
      }
      iterator = StreamIterator(response.stream);
      final bytes = BytesBuilder(copy: false);
      while (await execution.wait(
        () => iterator!.moveNext().timeout(requestBudget - started.elapsed),
      )) {
        final chunk = iterator.current;
        execution.receiveBytes(chunk.length);
        bytes.add(chunk);
      }
      execution.check();
      final successful =
          response.statusCode >= 200 && response.statusCode < 300;
      record(
        successful ? DiagnosticResult.success : DiagnosticResult.failed,
        successful
            ? DiagnosticReason.none
            : response.statusCode == 404
            ? DiagnosticReason.notFound
            : DiagnosticReason.httpFailure,
        status: response.statusCode,
      );
      return http.Response.bytes(
        bytes.takeBytes(),
        response.statusCode,
        headers: response.headers,
        request: request,
      );
    } on InboundStopped catch (stopped) {
      record(
        stopped.status == InboundRunStatus.cancelled
            ? DiagnosticResult.cancelled
            : DiagnosticResult.deferred,
        stopped.diagnosticReason,
      );
      execution.stop(stopped.status);
      rethrow;
    } catch (error) {
      record(
        DiagnosticResult.failed,
        timedOut
            ? DiagnosticReason.networkTimeout
            : classifyDiagnosticError(error),
      );
      rethrow;
    } finally {
      timer.cancel();
      if (!abort.isCompleted) abort.complete();
      owned?.close();
      await iterator?.cancel();
    }
  }
}
