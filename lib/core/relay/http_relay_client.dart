// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:http/http.dart' as http;
import 'dart:io';
import 'dart:async';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

import '../runtime/server_availability.dart';
import 'relay_client.dart';
import 'relay_http_blob_api.dart';
import 'relay_http_message_api.dart';
import 'relay_http_server_pool.dart';
import 'relay_http_transport.dart';
import 'relay_http_types.dart';
import 'relay_models.dart';
import 'relay_replication_policy.dart';
import 'relay_server_status.dart';
import '../messaging/inbound_execution.dart';
import 'bounded_relay_port.dart';
import 'bounded_relay_http_transport.dart';
import 'bounded_blob_download.dart';

export 'relay_server_status.dart';

class HttpRelayClient
    implements RelayClient, BoundedRelayPort, BoundedBlobDownloadPort {
  static const Duration _controlTimeout = Duration(seconds: 6);
  static const Duration _blobTimeout = Duration(seconds: 20);
  static const Duration _blobChunkUploadTimeout = Duration(seconds: 5);
  static const Duration _sharedHealthFreshness = Duration(seconds: 12);
  static const int _blobChunkSizeBytes = 1024 * 1024;
  static const int _blobChunkUploadConcurrency = 5;
  static const int _chunkedUploadThresholdBytes = 512 * 1024;
  static const int _maxActiveRelayPool = RelayReplicationPolicy.maxCandidates;
  static const int _writeQuorum =
      RelayReplicationPolicy.desiredSuccessfulReplicas;
  static const int _ackQuorum = 2;
  static const int _fetchPoolSize = 3;

  late final RelayHttpServerPool _serverPool;
  late final RelayHttpTransport _transport;
  late final RelayHttpMessageApi _messageApi;
  late final RelayHttpBlobApi _blobApi;
  void Function(RelayWriteReceipt receipt)? _writeReceiptReporter;

  HttpRelayClient({
    required List<String> servers,
    bool httpsOnly = false,
    http.Client? httpClient,
    ServerAvailability? Function(String endpoint)? availabilityLookup,
    Future<void> Function(List<String> endpoints)?
    refreshAvailabilityForEndpoints,
  }) {
    _serverPool = RelayHttpServerPool(
      httpsOnly: httpsOnly,
      maxActiveRelayPool: _maxActiveRelayPool,
      fetchPoolSize: _fetchPoolSize,
      sharedHealthFreshness: _sharedHealthFreshness,
      log: _log,
      probeServerHealth: _probeServerHealth,
      availabilityLookup: availabilityLookup,
      refreshAvailability: refreshAvailabilityForEndpoints,
    );
    _transport = RelayHttpTransport(httpClient: httpClient, log: _log);
    _messageApi = RelayHttpMessageApi(
      serverPool: _serverPool,
      transport: _transport,
      log: _log,
      controlTimeout: _controlTimeout,
      blobTimeout: _blobTimeout,
      writeQuorum: _writeQuorum,
      ackQuorum: _ackQuorum,
    );
    _blobApi = RelayHttpBlobApi(
      serverPool: _serverPool,
      transport: _transport,
      messageApi: _messageApi,
      log: _log,
      blobTimeout: _blobTimeout,
      blobChunkUploadTimeout: _blobChunkUploadTimeout,
      blobChunkSizeBytes: _blobChunkSizeBytes,
      blobChunkUploadConcurrency: _blobChunkUploadConcurrency,
      chunkedUploadThresholdBytes: _chunkedUploadThresholdBytes,
    );
    configureServers(servers);
  }

  void setAvailabilityLookup(
    ServerAvailability? Function(String endpoint)? availabilityLookup,
  ) {
    _serverPool.setAvailabilityLookup(availabilityLookup);
  }

  void setAvailabilityRefresh(
    Future<void> Function(List<String> endpoints)?
    refreshAvailabilityForEndpoints,
  ) {
    _serverPool.setAvailabilityRefresh(refreshAvailabilityForEndpoints);
  }

  void setAvailabilityReporter(
    void Function(
      String endpoint,
      ServerAvailability availability,
      String source,
    )?
    availabilityReporter,
  ) {
    _serverPool.setAvailabilityReporter(availabilityReporter);
  }

  /// Emits a sanitized write result for runtime diagnostics. The receipt never
  /// contains message plaintext, credentials, or push tokens.
  void setWriteReceiptReporter(
    void Function(RelayWriteReceipt receipt)? reporter,
  ) {
    _writeReceiptReporter = reporter;
  }

  void _log(String message) {
    AppFileLogger.log(
      '[relay_http] $message',
      diagnostic:
          message.startsWith('blob-fetch result ') ||
          message.startsWith('blob-upload result '),
    );
  }

  List<RelayServerStatus> get serverStatuses => _serverPool.serverStatuses;

  final Set<String> _boundedBlobDownloads = {};

  @override
  Future<BoundedBlobResult> downloadBlobBounded(
    String blobId,
    InboundExecution execution, {
    required String destination,
    required int maxBytes,
    List<String>? relayServers,
  }) async {
    if (!_boundedBlobDownloads.add(blobId)) {
      return const BoundedBlobResult(BoundedBlobStatus.partial);
    }
    try {
      execution.check(network: true);
      if (maxBytes <= 0 ||
          maxBytes > 8 * 1024 * 1024 ||
          ((maxBytes + 2) ~/ 3) * 4 + 16384 >
              execution.limits.maxBytes - execution.receivedBytes) {
        return const BoundedBlobResult(BoundedBlobStatus.partial);
      }
      final budget = execution.reserveBlob(maxBytes);
      final targeted = relayServers?.isNotEmpty == true
          ? _serverPool.resolveServers(relayServers!.take(3))
          : _serverPool.prioritizedServers(limit: 3);
      final candidates = {
        ...targeted,
        ..._serverPool.prioritizedServers(limit: _serverPool.totalServers),
      }.take(6).toList();
      var invalid = false;
      var storageFailure = false;
      final transport = BoundedRelayHttpTransport(
        parent: _transport,
        execution: execution,
      );
      for (var start = 0; start < candidates.length; start += 3) {
        execution.check(network: true);
        final batch = candidates.skip(start).take(3).toList();
        final cancellations = List.generate(
          batch.length,
          (_) => InboundCancellation(),
        );
        final paths = List.generate(
          batch.length,
          (i) => '$destination.replica$i',
        );
        ({int index, int bytes})? winner;
        try {
          await Future.wait(
            List.generate(batch.length, (i) async {
              final server = batch[i];
              try {
                final bytes = await transport.downloadBlob(
                  server.resolve('/relay/blob/${Uri.encodeComponent(blobId)}'),
                  blobId,
                  paths[i],
                  maxBytes,
                  requestCancellation: cancellations[i],
                );
                if (winner == null) {
                  winner = (index: i, bytes: bytes);
                  for (var other = 0; other < cancellations.length; other++) {
                    if (other != i) cancellations[other].cancel();
                  }
                }
                _serverPool.markHealthy(server);
              } on FormatException {
                invalid = true;
              } on FileSystemException {
                storageFailure = true;
              } on InboundStopped catch (stopped) {
                if (winner == null) rethrow;
                // Winner locally aborts only redundant replica requests.
                if (stopped.status != InboundRunStatus.cancelled) rethrow;
              } catch (_) {
                _serverPool.markUnhealthy(server, 'bounded blob unavailable');
              }
            }),
          );
          execution.check();
          if (winner case final complete?) {
            await File(paths[complete.index]).rename(destination);
            budget.complete(complete.bytes);
            return BoundedBlobResult(
              BoundedBlobStatus.complete,
              bytes: complete.bytes,
            );
          }
        } finally {
          for (final cancel in cancellations) {
            cancel.cancel();
          }
          for (final path in paths) {
            final file = File(path);
            if (await file.exists()) await file.delete();
          }
        }
      }
      return BoundedBlobResult(
        storageFailure
            ? BoundedBlobStatus.storageUnavailable
            : invalid
            ? BoundedBlobStatus.invalid
            : BoundedBlobStatus.networkUnavailable,
      );
    } on FileSystemException {
      return const BoundedBlobResult(BoundedBlobStatus.storageUnavailable);
    } on InboundStopped catch (stopped) {
      return BoundedBlobResult(switch (stopped.status) {
        InboundRunStatus.cancelled => BoundedBlobStatus.cancelled,
        InboundRunStatus.deadlineReached => BoundedBlobStatus.deadlineReached,
        _ => BoundedBlobStatus.partial,
      });
    } finally {
      _boundedBlobDownloads.remove(blobId);
    }
  }

  RelayHttpMessageApi _boundedApi(InboundExecution execution) =>
      RelayHttpMessageApi(
        serverPool: _serverPool,
        transport: BoundedRelayHttpTransport(
          parent: _transport,
          execution: execution,
          endpointSlot: _serverPool.diagnosticSlot,
        ),
        log: (_) {},
        controlTimeout: _controlTimeout,
        blobTimeout: _blobTimeout,
        writeQuorum: _writeQuorum,
        ackQuorum: _ackQuorum,
      );

  @override
  Future<RelayFetchResult> fetchBounded(
    String recipientId,
    InboundExecution execution, {
    String? cursor,
    List<String>? relayServers,
    String? priorityEnvelopeId,
  }) async {
    execution.check(network: true);
    if (priorityEnvelopeId != null &&
        (priorityEnvelopeId.isEmpty ||
            priorityEnvelopeId.length > 512 ||
            priorityEnvelopeId.trim() != priorityEnvelopeId ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(priorityEnvelopeId))) {
      throw const InboundStopped(
        InboundRunStatus.fatalConfigurationError,
        reason: DiagnosticReason.invalidEnvelope,
      );
    }
    final api = _boundedApi(execution);
    final targets = relayServers?.isNotEmpty == true
        ? _serverPool.resolveServers(relayServers!.take(_fetchPoolSize))
        : await execution.wait(
            () => _serverPool.boundedFetchTargets(
              checkAdmission: () => execution.check(network: true),
              probe: (server) async {
                try {
                  final response = await api.transport.sendGet(
                    server.resolve('/health'),
                    timeout: execution.remaining,
                  );
                  final healthy =
                      response != null &&
                      response.statusCode >= 200 &&
                      response.statusCode < 300;
                  if (healthy) {
                    _serverPool.markHealthy(server);
                  } else {
                    _serverPool.markUnhealthy(
                      server,
                      'bounded health unavailable',
                    );
                  }
                  return healthy;
                } on InboundStopped {
                  rethrow;
                } catch (_) {
                  _serverPool.markUnhealthy(
                    server,
                    'bounded health unavailable',
                  );
                  return false;
                }
              },
            ),
            network: true,
          );
    execution.check(network: true);
    if (targets.isEmpty) {
      return RelayFetchResult(
        messages: const [],
        cursor: cursor,
        hadSuccessfulServer: false,
        allServersUnavailable: true,
      );
    }
    if (priorityEnvelopeId != null) {
      return _fetchBoundedTarget(
        api,
        recipientId,
        execution,
        targets: targets.take(_fetchPoolSize).toList(growable: false),
        cursor: cursor,
        target: priorityEnvelopeId,
      );
    }
    final result = await execution.wait(
      () => api.fetchFromServers(
        recipientId,
        servers: targets
            .take(_fetchPoolSize)
            .map((uri) => uri.toString())
            .toList(),
        cursor: cursor,
        limit: execution.limits.maxMessages,
        refreshHealth: false,
      ),
      network: true,
    );
    execution
        .check(); // Existing API catches transport errors; preserve stop reason.
    return result;
  }

  /// Advisory request-local search only. It never persists a cursor or ACKs
  /// skipped envelopes. Every response shares the original HTTP/deadline budget.
  Future<RelayFetchResult> _fetchBoundedTarget(
    RelayHttpMessageApi api,
    String recipientId,
    InboundExecution execution, {
    required List<Uri> targets,
    required String? cursor,
    required String target,
  }) async {
    const maxPages = 3;
    const maxRetained = 30;
    final retained = <String, RelayFetchedEnvelope>{};
    final cursors = {for (final uri in targets) uri: cursor};
    final seenCursors = {
      for (final uri in targets) uri: <String>{?cursor},
    };
    var active = targets;
    var hadSuccess = false;
    var hadReachable = false;
    var reason = DiagnosticReason.notFound;
    var incomplete = false;
    var stalled = false;
    return execution.diagnostic.trace(
      DiagnosticEventCode.relayFetch,
      DiagnosticComponent.relay,
      DiagnosticStage.download,
      () async {
        for (var page = 1; page <= maxPages && active.isNotEmpty; page++) {
          execution.check(network: true);
          execution.diagnostic.event(
            DiagnosticEventCode.relayFetch,
            DiagnosticComponent.relay,
            DiagnosticStage.download,
            DiagnosticResult.start,
            checkpoint: DiagnosticCheckpoint.relayNotificationTargetScan,
            attempt: page,
            count: retained.length,
          );
          final outcomes = await execution.wait(
            () => Future.wait([
              for (final uri in active)
                api.fetchFromServer(
                  uri,
                  recipientId,
                  cursor: cursors[uri],
                  limit: execution.limits.maxMessages,
                ),
            ]),
            network: true,
          );
          execution.check(network: true);
          final next = <Uri>[];
          for (var index = 0; index < active.length; index++) {
            final uri = active[index];
            final outcome = outcomes[index];
            hadReachable |= outcome.reachable || outcome.success;
            if (!outcome.success) {
              incomplete = true;
              continue;
            }
            hadSuccess = true;
            for (final envelope in outcome.messages) {
              final previous = retained[envelope.id];
              if (previous == null && retained.length >= maxRetained) continue;
              final replicas = <String>{
                ...?previous?.relayServers,
                uri.toString(),
              }.toList()..sort();
              retained[envelope.id] = RelayFetchedEnvelope(
                envelope: previous?.envelope ?? envelope,
                relayServers: replicas,
              );
            }
            // Each replica retains its own opaque cursor. A cursor from another
            // replica can reset its pagination to the first poison page.
            if (outcome.messages.length >= execution.limits.maxMessages) {
              final value = outcome.cursor;
              if (value == null || !seenCursors[uri]!.add(value)) {
                stalled = true;
              } else {
                cursors[uri] = value;
                next.add(uri);
              }
            }
          }
          if (retained.containsKey(target)) {
            reason = DiagnosticReason.none;
            break;
          }
          active = next;
          if (retained.length >= maxRetained ||
              (page == maxPages && active.isNotEmpty)) {
            reason = DiagnosticReason.relayTargetScanLimit;
            break;
          }
          reason = stalled
              ? DiagnosticReason.relayTargetScanNoProgress
              : incomplete
              ? DiagnosticReason.relayUnavailable
              : DiagnosticReason.notFound;
        }
        final selected = retained.values.toList()
          ..sort(
            (a, b) => a.envelope.timestampMs.compareTo(b.envelope.timestampMs),
          );
        final targetIndex = selected.indexWhere(
          (item) => item.envelope.id == target,
        );
        // Preserve existing control/media ordering if the target already fits
        // the handling window. Only bypass a prefix that would exhaust it.
        if (targetIndex >= execution.limits.maxMessages) {
          selected.insert(0, selected.removeAt(targetIndex));
        }
        execution.diagnostic.event(
          DiagnosticEventCode.relayFetch,
          DiagnosticComponent.relay,
          DiagnosticStage.download,
          retained.containsKey(target)
              ? DiagnosticResult.success
              : DiagnosticResult.deferred,
          checkpoint: DiagnosticCheckpoint.relayNotificationTargetScan,
          reason: reason,
          count: retained.length,
        );
        return RelayFetchResult(
          fetchedMessages: selected
              .take(execution.limits.maxMessages)
              .toList(growable: false),
          // This search cursor is never a foreground delivery commitment.
          cursor: cursor,
          hadSuccessfulServer: hadSuccess,
          allServersUnavailable: !hadReachable,
        );
      },
      checkpoint: DiagnosticCheckpoint.relayNotificationTargetScan,
      outcome: (_) => retained.containsKey(target)
          ? DiagnosticResult.success
          : DiagnosticResult.deferred,
      reason: (_) => reason,
    );
  }

  @override
  Future<RelayAckReceipt> ackBounded(
    RelayAck ack,
    InboundExecution execution, {
    required List<String> relayServers,
  }) async {
    execution.check(network: true);
    if (relayServers.isEmpty) {
      throw const InboundStopped(InboundRunStatus.retryRequired);
    }
    // At most the three fetched replicas are admitted by this bounded path.
    return execution.wait(
      () => _boundedApi(
        execution,
      ).ack(ack, relayServers: relayServers.take(_fetchPoolSize).toList()),
      network: true,
    );
  }

  @override
  Future<RelayWriteReceipt> store(
    RelayEnvelope envelope, {
    List<String> preferredServers = const <String>[],
  }) async {
    try {
      final receipt = await _messageApi.store(
        envelope,
        preferredServers: preferredServers,
      );
      _writeReceiptReporter?.call(receipt);
      return receipt;
    } on RelayWriteException catch (error) {
      _writeReceiptReporter?.call(error.receipt);
      rethrow;
    }
  }

  @override
  Future<RelayWriteReceipt> storeGroup(RelayGroupEnvelope envelope) async {
    try {
      final receipt = await _messageApi.storeGroup(envelope);
      _writeReceiptReporter?.call(receipt);
      return receipt;
    } on RelayWriteException catch (error) {
      _writeReceiptReporter?.call(error.receipt);
      rethrow;
    }
  }

  @override
  Future<RelayWriteReceipt> updateGroupMembers(
    RelayGroupMembersUpdateEnvelope envelope,
  ) async {
    try {
      final receipt = await _messageApi.updateGroupMembers(envelope);
      _writeReceiptReporter?.call(receipt);
      return receipt;
    } on RelayWriteException catch (error) {
      _writeReceiptReporter?.call(error.receipt);
      rethrow;
    }
  }

  @override
  Future<void> registerPushToken({
    required String peerId,
    required String token,
  }) {
    return _messageApi.registerPushToken(peerId: peerId, token: token);
  }

  @override
  Future<void> unregisterPushToken({
    required String peerId,
    required String token,
  }) {
    return _messageApi.unregisterPushToken(peerId: peerId, token: token);
  }

  @override
  Future<void> storeBlob(
    RelayBlobUploadEnvelope envelope, {
    RelayUploadProgressCallback? onProgress,
  }) {
    return _blobApi.storeBlob(envelope, onProgress: onProgress);
  }

  @override
  Future<RelayBlobStoreReceipt> storeBlobWithReceipt(
    RelayBlobUploadEnvelope envelope, {
    RelayUploadProgressCallback? onProgress,
  }) => _blobApi.storeBlobWithReceipt(envelope, onProgress: onProgress);

  @override
  Future<RelayBlobDownload> fetchBlob(
    String blobId, {
    List<String>? relayServers,
    RelayDownloadProgressCallback? onProgress,
  }) async {
    // Same Relay owner arbitrates foreground and bounded work. Busy is retryable;
    // never race two writable network consumers for one immutable blob.
    if (!_boundedBlobDownloads.add(blobId)) throw RelayUnavailableException();
    try {
      return await _blobApi.fetchBlob(
        blobId,
        relayServers: relayServers,
        onProgress: onProgress,
      );
    } finally {
      _boundedBlobDownloads.remove(blobId);
    }
  }

  @override
  Future<RelayFetchResult> fetch(
    String recipientId, {
    String? cursor,
    int limit = 100,
  }) {
    return _messageApi.fetch(recipientId, cursor: cursor, limit: limit);
  }

  @override
  Future<RelayFetchResult> fetchFromServers(
    String recipientId, {
    required List<String> servers,
    String? cursor,
    int limit = 100,
  }) {
    return _messageApi.fetchFromServers(
      recipientId,
      servers: servers,
      cursor: cursor,
      limit: limit,
    );
  }

  @override
  Future<RelayAckReceipt> ack(
    RelayAck ack, {
    List<String> relayServers = const <String>[],
  }) => _messageApi.ack(ack, relayServers: relayServers);

  @override
  void configureServers(List<String> servers) {
    _serverPool.configureServers(servers);
  }

  Future<bool> _probeServerHealth(Uri server) async {
    try {
      final response = await _transport.sendGet(
        server.resolve('/health'),
        timeout: const Duration(seconds: 2),
      );
      if (response == null) {
        _serverPool.markUnhealthy(server, 'health timeout');
        return false;
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        _serverPool.markHealthy(server);
        return true;
      }
      _serverPool.markUnhealthy(server, 'health ${response.statusCode}');
      return false;
    } catch (_) {
      _serverPool.markUnhealthy(server, 'health error');
      return false;
    }
  }
}
