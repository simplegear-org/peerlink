// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

import 'relay_http_server_pool.dart';
import 'relay_http_transport.dart';
import 'relay_http_types.dart';
import 'relay_models.dart';
import 'relay_replication_policy.dart';

class RelayHttpMessageApi {
  final RelayHttpServerPool serverPool;
  final RelayHttpTransport transport;
  final void Function(String message) log;
  final Duration controlTimeout;
  final Duration blobTimeout;
  final int writeQuorum;
  final int ackQuorum;

  const RelayHttpMessageApi({
    required this.serverPool,
    required this.transport,
    required this.log,
    required this.controlTimeout,
    required this.blobTimeout,
    required this.writeQuorum,
    required this.ackQuorum,
  });

  Future<RelayWriteReceipt> store(
    RelayEnvelope envelope, {
    List<String> preferredServers = const <String>[],
  }) {
    return postToQuorum(
      '/relay/store',
      envelope.toJson(),
      operationName: 'store',
      quorum: writeQuorum,
      objectId: envelope.id,
      preferredServers: preferredServers,
    );
  }

  Future<RelayWriteReceipt> storeGroup(RelayGroupEnvelope envelope) {
    return postToQuorum(
      '/relay/group/store',
      envelope.toJson(),
      operationName: 'group-store',
      quorum: writeQuorum,
      objectId: envelope.id,
    );
  }

  Future<RelayWriteReceipt> updateGroupMembers(
    RelayGroupMembersUpdateEnvelope envelope,
  ) {
    return postToQuorum(
      '/relay/group/members/update',
      envelope.toJson(),
      operationName: 'group-members-update',
      quorum: writeQuorum,
      minimumSuccessCount: 1,
      objectId: envelope.groupId,
    );
  }

  Future<void> registerPushToken({
    required String peerId,
    required String token,
  }) {
    return postToQuorum(
      '/relay/push/register',
      <String, dynamic>{'peerId': peerId, 'token': token},
      operationName: 'push-register',
      quorum: 1,
      objectId: peerId,
    );
  }

  Future<void> unregisterPushToken({
    required String peerId,
    required String token,
  }) {
    return postToQuorum(
      '/relay/push/unregister',
      <String, dynamic>{'peerId': peerId, 'token': token},
      operationName: 'push-unregister',
      quorum: 1,
      objectId: peerId,
    );
  }

  Future<RelayAckReceipt> ack(
    RelayAck ack, {
    List<String> relayServers = const <String>[],
  }) async {
    if (relayServers.isEmpty) {
      final receipt = await postToQuorum(
        '/relay/ack',
        ack.toJson(),
        operationName: 'ack',
        quorum: ackQuorum,
        objectId: ack.id,
      );
      return RelayAckReceipt(
        successfulServerUrls: receipt.serverUrls,
        failedServerUrls: const <String>[],
      );
    }

    final targets = serverPool.resolveServers(relayServers);
    if (targets.isEmpty) {
      log('relay ack targeted skip reason=no valid replica locations');
      return RelayAckReceipt(
        successfulServerUrls: const <String>[],
        failedServerUrls: relayServers.toSet().toList(growable: false)..sort(),
      );
    }

    final body = jsonEncode(ack.toJson());
    final outcomes = await Future.wait(
      targets.map(
        (server) => postToServer(
          server,
          '/relay/ack',
          body,
          operationName: 'ack',
          timeout: controlTimeout,
        ),
      ),
    );
    final successfulServerUrls = <String>[];
    final failedServerUrls = <String>[];
    for (var index = 0; index < outcomes.length; index++) {
      if (outcomes[index].success) {
        successfulServerUrls.add(targets[index].toString());
      } else {
        failedServerUrls.add(targets[index].toString());
      }
    }
    successfulServerUrls.sort();
    failedServerUrls.sort();
    if (failedServerUrls.isNotEmpty) {
      log(
        'relay ack partial id=${ack.id} success=${successfulServerUrls.length}/${targets.length} '
        'failed=${failedServerUrls.join(',')}',
      );
    }
    return RelayAckReceipt(
      successfulServerUrls: successfulServerUrls,
      failedServerUrls: failedServerUrls,
    );
  }

  Future<RelayWriteReceipt> postToQuorum(
    String path,
    Map<String, dynamic> payload, {
    required String operationName,
    required int quorum,
    required String objectId,
    int? minimumSuccessCount,
    Iterable<String> preferredServers = const <String>[],
  }) => AppFileLogger.context.trace(
    DiagnosticEventCode.relayDispatch,
    DiagnosticComponent.relay,
    DiagnosticStage.dispatch,
    () async {
      if (serverPool.isEmpty) {
        log('relay $operationName skip reason=no relay servers');
        throw RelayUnavailableException();
      }

      final body = jsonEncode(payload);
      final errors = <String>[];
      final failedRelayReasons = <String, String>{};
      var successCount = 0;
      final successfulServers = <String>[];
      final targets = await serverPool.writeTargets(
        preferredServers: preferredServers,
      );
      if (targets.isEmpty) {
        log('relay $operationName skip reason=relay servers unavailable');
        throw RelayUnavailableException(
          details: RelayUnavailableException.unavailable,
        );
      }

      final outcomes = await Future.wait(
        targets.map(
          (server) => postToServer(
            server,
            path,
            body,
            operationName: operationName,
            timeout: controlTimeout,
          ),
        ),
      );

      for (var index = 0; index < outcomes.length; index++) {
        final outcome = outcomes[index];
        if (outcome.success) {
          successCount += 1;
          successfulServers.add(targets[index].toString());
        } else if (outcome.error != null) {
          final reason = _sanitizeFailureReason(outcome.error!);
          errors.add(reason);
          failedRelayReasons[targets[index].toString()] = reason;
        } else {
          failedRelayReasons[targets[index].toString()] = 'request_failed';
        }
      }

      final requiredSuccessCount = effectiveQuorum(targets.length, quorum);
      final receipt = RelayWriteReceipt(
        objectId: objectId,
        attemptedRelayIds:
            targets.map((target) => target.toString()).toList(growable: false)
              ..sort(),
        successfulRelayIds: successfulServers.toSet().toList(growable: false)
          ..sort(),
        failedRelayReasons: Map<String, String>.unmodifiable(
          failedRelayReasons,
        ),
        requiredSuccessCount: requiredSuccessCount,
        quorumSatisfied: successCount >= requiredSuccessCount,
        completedAt: DateTime.now().toUtc(),
      );
      if (receipt.quorumSatisfied) {
        if (errors.isNotEmpty) {
          log(
            'relay $operationName quorum-met success=$successCount/${targets.length} '
            'errors=${errors.join(' | ')}',
          );
        }
        return receipt;
      }

      final minimumRequired = minimumSuccessCount == null
          ? requiredSuccessCount
          : minimumSuccessCount.clamp(1, requiredSuccessCount);
      if (successCount >= minimumRequired) {
        log(
          'relay $operationName degraded success=$successCount/${targets.length} '
          'required=$requiredSuccessCount minimum=$minimumRequired '
          'successful=${receipt.successfulRelayIds.join(',')} '
          'failed=${receipt.failedRelayReasons}',
        );
        return receipt;
      }

      if (operationName == 'group-members-update' &&
          errors
                  .where(
                    (e) =>
                        e == DiagnosticReason.groupAdminDelegationRejected.name,
                  )
                  .length >=
              requiredSuccessCount) {
        throw RelayAdminDelegationRejected(receipt);
      }
      if (operationName == 'group-store') {
        for (final rejection in [
          RelayGroupMembershipRejected.sender(receipt),
          RelayGroupMembershipRejected.recipient(receipt),
        ]) {
          if (errors
                  .where((e) => e == rejection.diagnosticReason.name)
                  .length >=
              requiredSuccessCount) {
            throw rejection;
          }
        }
        log(
          'relay group-store failed success=$successCount/${targets.length} '
          'required=$requiredSuccessCount '
          'errors=${errors.join(' | ')}',
        );
      }
      throw RelayWriteException(receipt);
    },
    outcome: (receipt) => receipt.quorumSatisfied
        ? DiagnosticResult.success
        : DiagnosticResult.deferred,
    reason: (receipt) => receipt.quorumSatisfied
        ? DiagnosticReason.none
        : DiagnosticReason.quorumNotReached,
  );

  String _sanitizeFailureReason(String value) {
    final normalized = value
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'https?://[^\s]+'), '<endpoint>')
        .trim();
    if (normalized.isEmpty) return 'request_failed';
    return normalized.length <= 120 ? normalized : normalized.substring(0, 120);
  }

  Future<void> postUntilSuccess(
    String path,
    Map<String, dynamic> payload, {
    required String operationName,
  }) async {
    if (serverPool.isEmpty) {
      log('relay $operationName skip reason=no relay servers');
      throw RelayUnavailableException();
    }

    final body = jsonEncode(payload);
    final errors = <String>[];
    final targets = await serverPool.liveServers(
      limit: serverPool.maxActiveRelayPool,
    );
    if (targets.isEmpty) {
      log('relay $operationName skip reason=relay servers unavailable');
      throw RelayUnavailableException(
        details: RelayUnavailableException.unavailable,
      );
    }

    final outcomes = await Future.wait(
      targets.map(
        (server) => postToServer(
          server,
          path,
          body,
          operationName: operationName,
          timeout: blobTimeout,
        ),
      ),
    );

    for (final outcome in outcomes) {
      if (outcome.success) {
        return;
      }
      if (outcome.error != null) {
        errors.add(outcome.error!);
      }
    }

    throw Exception('Relay $operationName failed: ${errors.join(' | ')}');
  }

  Future<RelayFetchResult> fetch(
    String recipientId, {
    String? cursor,
    int limit = 100,
  }) async {
    if (serverPool.isEmpty) {
      log('fetch skip recipient=$recipientId reason=no relay servers');
      return RelayFetchResult(
        messages: const [],
        cursor: cursor,
        hadSuccessfulServer: false,
        allServersUnavailable: false,
      );
    }

    final targets = await serverPool.fetchTargets();
    if (targets.isEmpty) {
      log('fetch skip recipient=$recipientId reason=relay servers unavailable');
      return RelayFetchResult(
        messages: const [],
        cursor: cursor,
        hadSuccessfulServer: false,
        allServersUnavailable: true,
      );
    }

    return _fetchAcrossTargets(
      recipientId,
      targets: targets,
      cursor: cursor,
      limit: limit,
    );
  }

  Future<RelayFetchResult> fetchFromServers(
    String recipientId, {
    required List<String> servers,
    String? cursor,
    int limit = 100,
    bool refreshHealth = true,
  }) async {
    final targets = serverPool.resolveServers(servers);
    if (targets.isEmpty) {
      log(
        'fetch-targeted skip recipient=$recipientId reason=no valid relay servers',
      );
      return RelayFetchResult(
        messages: const [],
        cursor: cursor,
        hadSuccessfulServer: false,
        allServersUnavailable: false,
      );
    }
    if (refreshHealth) await serverPool.refreshSharedHealthIfStale(targets);
    return _fetchAcrossTargets(
      recipientId,
      targets: targets,
      cursor: cursor,
      limit: limit,
    );
  }

  Future<RelayFetchOutcome> fetchFromServer(
    Uri server,
    String recipientId, {
    String? cursor,
    required int limit,
  }) async {
    final queryParameters = <String, String>{
      'to': recipientId,
      'limit': limit.toString(),
    };
    if (cursor != null) {
      queryParameters['cursor'] = cursor;
    }
    final uri = server.replace(
      path: '/relay/fetch',
      queryParameters: queryParameters,
    );

    try {
      final response = await transport.sendGet(uri, timeout: controlTimeout);
      if (response == null) {
        serverPool.markUnhealthy(server, 'fetch timeout');
        log('fetch timeout server=${server.toString()} recipient=$recipientId');
        return const RelayFetchOutcome();
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        if (response.statusCode >= 400 && response.statusCode < 500) {
          serverPool.markHealthy(server);
          log(
            'fetch rejected server=${server.toString()} '
            'recipient=$recipientId status=${response.statusCode}',
          );
          return const RelayFetchOutcome(reachable: true);
        }
        serverPool.markUnhealthy(server, 'fetch ${response.statusCode}');
        log(
          'fetch failed server=${server.toString()} '
          'recipient=$recipientId status=${response.statusCode}',
        );
        return const RelayFetchOutcome();
      }
      serverPool.markHealthy(server);

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return const RelayFetchOutcome(reachable: true);
      }

      final messagesRaw = decoded['messages'];
      final cursorRaw = decoded['cursor'];
      if (messagesRaw is! List) {
        return const RelayFetchOutcome(reachable: true);
      }

      final messages = <RelayEnvelope>[];
      for (final item in messagesRaw) {
        if (item is Map<String, dynamic>) {
          messages.add(RelayEnvelope.fromJson(item));
        }
      }
      final nextCursor = cursorRaw is String ? cursorRaw : cursor;
      final groupCount = messages
          .where((item) => (item.groupId ?? '').trim().isNotEmpty)
          .length;
      if (messages.isNotEmpty || groupCount > 0) {
        log(
          'fetch ok server=${server.toString()} recipient=$recipientId '
          'messages=${messages.length} groupMessages=$groupCount cursor=$nextCursor',
        );
      }
      return RelayFetchOutcome(
        success: true,
        reachable: true,
        serverUrl: server.toString(),
        messages: messages,
        cursor: nextCursor,
      );
    } on HttpException {
      serverPool.markUnhealthy(server, 'fetch http');
      log(
        'fetch http error server=${server.toString()} recipient=$recipientId',
      );
      return const RelayFetchOutcome();
    } catch (_) {
      serverPool.markUnhealthy(server, 'fetch error');
      log('fetch error server=${server.toString()} recipient=$recipientId');
      return const RelayFetchOutcome();
    }
  }

  Future<RelayPostOutcome> postToServer(
    Uri server,
    String path,
    String body, {
    required String operationName,
    required Duration timeout,
  }) async {
    final diagnostic = AppFileLogger.context;
    final elapsed = Stopwatch()..start();
    void record(
      DiagnosticResult result, {
      DiagnosticReason reason = DiagnosticReason.none,
      int? status,
    }) {
      diagnostic.event(
        DiagnosticEventCode.relayAttempt,
        DiagnosticComponent.relay,
        DiagnosticStage.dispatch,
        result,
        reason: reason,
        elapsed: elapsed.elapsed,
        endpointSlot: serverPool.diagnosticSlot(server),
        candidates: serverPool.totalServers,
        httpStatus: status,
      );
    }

    record(DiagnosticResult.start);
    final uri = server.resolve(path);
    try {
      final response = await transport.sendPost(
        uri,
        body: body,
        timeout: timeout,
      );
      if (response == null) {
        record(
          DiagnosticResult.failed,
          reason: DiagnosticReason.transportUnavailable,
        );
        serverPool.markUnhealthy(server, '$operationName timeout');
        return RelayPostOutcome(error: '$operationName timeout');
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        record(DiagnosticResult.success, status: response.statusCode);
        serverPool.markHealthy(server);
        if (operationName == 'group-store') {
          log(
            'relay group-store ok server=${server.toString()} '
            'status=${response.statusCode} body=${response.body}',
          );
        }
        return const RelayPostOutcome(success: true);
      }

      if ((operationName == 'group-store' ||
              operationName == 'group-members-update') &&
          response.statusCode == 403) {
        Object? rejection;
        try {
          rejection = jsonDecode(response.body);
        } on FormatException {
          // Unknown bodies follow the normal HTTP failure path.
        }
        final reason = switch (rejection) {
          {'error': 'admin delegation revoked' || 'admin delegation expired'}
              when operationName == 'group-members-update' =>
            DiagnosticReason.groupAdminDelegationRejected,
          {'error': 'sender is not a group member'}
              when operationName == 'group-store' =>
            DiagnosticReason.groupSenderNotMember,
          {'error': 'recipient is not a group member'}
              when operationName == 'group-store' =>
            DiagnosticReason.groupRecipientNotMember,
          _ => null,
        };
        if (reason != null) {
          record(DiagnosticResult.failed, reason: reason, status: 403);
          serverPool.markHealthy(server);
          return RelayPostOutcome(error: reason.name);
        }
      }
      record(
        DiagnosticResult.failed,
        reason: response.statusCode == 401 || response.statusCode == 403
            ? DiagnosticReason.authenticationFailure
            : DiagnosticReason.httpFailure,
        status: response.statusCode,
      );
      // A client/request validation error proves that the relay is reachable.
      // Do not put the only configured relay into its network-failure cooldown
      // after an authorization or membership rejection: doing so prevents the
      // caller from delivering the corrective group controls and blocks every
      // subsequent message until the cooldown expires.
      if (response.statusCode >= 400 && response.statusCode < 500) {
        serverPool.markHealthy(server);
      } else {
        serverPool.markUnhealthy(
          server,
          '$operationName ${response.statusCode}',
        );
      }

      if (operationName == 'group-store') {
        log(
          'relay group-store rejected server=${server.toString()} '
          'status=${response.statusCode} body=${response.body}',
        );
      }

      final normalizedBody = response.body.toLowerCase();
      if (response.statusCode == 401 &&
          normalizedBody.contains('invalid signature')) {
        log(
          '$operationName signature rejected server=${server.toString()} '
          'status=${response.statusCode} body=${response.body}',
        );
      }
      return RelayPostOutcome(
        error: '$operationName ${response.statusCode}: ${response.body}',
      );
    } on HttpException catch (e) {
      record(DiagnosticResult.failed, reason: DiagnosticReason.httpFailure);
      serverPool.markUnhealthy(server, '$operationName http');
      return RelayPostOutcome(error: '$operationName http: $e');
    } catch (e) {
      record(DiagnosticResult.failed, reason: classifyDiagnosticError(e));
      serverPool.markUnhealthy(server, '$operationName error');
      return RelayPostOutcome(error: e.toString());
    }
  }

  int effectiveQuorum(int available, int requested) {
    if (requested <= 1) {
      return available <= 0 ? 0 : 1;
    }
    return RelayReplicationPolicy.requiredSuccessfulReplicas(available);
  }

  Future<RelayFetchResult> _fetchAcrossTargets(
    String recipientId, {
    required List<Uri> targets,
    required String? cursor,
    required int limit,
  }) async {
    final envelopesById = <String, RelayFetchedEnvelope>{};
    final outcomes = await Future.wait(
      targets.map(
        (server) =>
            fetchFromServer(server, recipientId, cursor: cursor, limit: limit),
      ),
    );

    var successCount = 0;
    String? nextCursor = cursor;

    for (final outcome in outcomes) {
      if (!outcome.success) {
        continue;
      }
      successCount += 1;
      if (outcome.cursor != null) {
        nextCursor = outcome.cursor;
      }
      for (final envelope in outcome.messages) {
        final existing = envelopesById[envelope.id];
        final relayServers = <String>{
          ...?existing?.relayServers,
          if (outcome.serverUrl != null) outcome.serverUrl!,
        }.toList(growable: false)..sort();
        envelopesById[envelope.id] = RelayFetchedEnvelope(
          envelope: existing?.envelope ?? envelope,
          relayServers: relayServers,
        );
      }
    }

    if (successCount > 0) {
      final fetchedMessages = envelopesById.values.toList(growable: false)
        ..sort(
          (a, b) => a.envelope.timestampMs.compareTo(b.envelope.timestampMs),
        );
      return RelayFetchResult(
        fetchedMessages: fetchedMessages,
        cursor: nextCursor,
        hadSuccessfulServer: true,
        allServersUnavailable: false,
      );
    }

    return RelayFetchResult(
      messages: const [],
      cursor: cursor,
      hadSuccessfulServer: false,
      allServersUnavailable:
          outcomes.isNotEmpty && !outcomes.any((outcome) => outcome.reachable),
    );
  }
}
