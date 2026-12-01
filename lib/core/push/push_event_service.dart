// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../security/identity_service.dart';
import '../runtime/server_availability.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import 'push_api_client.dart';
import 'push_event_factory.dart';
import 'push_payload_size_limiter.dart';

class PushEventService {
  PushEventService({
    required this.identity,
    required this.pushApiClient,
    required this.resolvePushBaseUris,
    required this.pushBearerToken,
    required this.log,
    this.payloadSizeLimiter = const PushPayloadSizeLimiter(),
    List<Uri> Function()? routedPushBaseUris,
    void Function(Uri endpoint, ServerAvailability availability)?
    reportAvailability,
  }) : _routedPushBaseUris = routedPushBaseUris,
       _reportAvailability = reportAvailability;

  final IdentityService identity;
  final PushApiClient pushApiClient;
  final List<Uri> Function() resolvePushBaseUris;
  final String? Function() pushBearerToken;
  final void Function(String message) log;
  final PushPayloadSizeLimiter payloadSizeLimiter;
  List<Uri> Function()? _routedPushBaseUris;
  void Function(Uri endpoint, ServerAvailability availability)?
  _reportAvailability;

  void setRouting({
    required List<Uri> Function() candidates,
    required void Function(Uri endpoint, ServerAvailability availability)
    reportAvailability,
  }) {
    _routedPushBaseUris = candidates;
    _reportAvailability = reportAvailability;
  }

  Future<void> send(PushEventDraft draft, {required String logLabel}) async {
    await _send(draft, logLabel: logLabel);
  }

  Future<void> sendGroupKeyControlWake({
    required String recipient,
    required String groupId,
    required int version,
    PushServersMetadata? servers,
    PushRelayHint? relayHint,
  }) async {
    final context = AppFileLogger.context;
    await context.trace(
      DiagnosticEventCode.groupControlWake,
      DiagnosticComponent.push,
      DiagnosticStage.dispatch,
      () => _send(
        const PushEventFactory().buildGroupKeyControlWake(
          senderUserId: identity.nodeId,
          recipient: recipient,
          messageId: context.operationId,
          groupId: groupId,
          version: version,
          servers: servers,
          relayHint: relayHint,
        ),
        logLabel: 'group key control wake',
      ),
      outcome: (sent) =>
          sent ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (sent) =>
          sent ? DiagnosticReason.none : DiagnosticReason.invalidConfiguration,
      captureFailure: true,
    );
  }

  Future<bool> _send(PushEventDraft draft, {required String logLabel}) async {
    final pushBaseUris = _routedPushBaseUris?.call() ?? resolvePushBaseUris();
    if (pushBaseUris.isEmpty) {
      log('$logLabel skip: no endpoint');
      return false;
    }
    final bearerToken = pushBearerToken();
    final payload = payloadSizeLimiter.compact(draft.payload);
    final originalSize = payloadSizeLimiter.transportSizeBytes(draft.payload);
    final compactedSize = payloadSizeLimiter.transportSizeBytes(payload);
    if (compactedSize < originalSize) {
      log('$logLabel compacted payload bytes=$originalSize->$compactedSize');
    }
    Object? lastError;
    StackTrace? lastStackTrace;
    for (final pushBaseUri in pushBaseUris) {
      try {
        await pushApiClient.sendPushEvent(
          baseUri: pushBaseUri,
          identity: identity,
          senderUserId: identity.nodeId,
          recipientUserIds: draft.recipientUserIds,
          payload: payload,
          notification: draft.notification,
          delivery: draft.delivery,
          bearerToken: bearerToken,
        );
        _reportAvailability?.call(
          pushBaseUri,
          ServerAvailability.available(checkedAt: DateTime.now()),
        );
        // All configured Push endpoints can address the same FCM/APNs token.
        // One accepted endpoint is enough; broadcasting duplicates would cause
        // duplicate wake-ups (and, for any provider fault, duplicate trays).
        return true;
      } catch (error, stackTrace) {
        _reportAvailability?.call(
          pushBaseUri,
          ServerAvailability.unavailable(
            error: _sanitizedFailure(error),
            checkedAt: DateTime.now(),
          ),
        );
        lastError = error;
        lastStackTrace = stackTrace;
        log('$logLabel endpoint failed');
      }
    }
    if (lastError != null && lastStackTrace != null) {
      Error.throwWithStackTrace(lastError, lastStackTrace);
    }
    return false;
  }

  String _sanitizedFailure(Object error) {
    final value = error.toString().replaceAll(
      RegExp(r'https?://[^\s]+'),
      '<endpoint>',
    );
    return value.length <= 120 ? value : value.substring(0, 120);
  }
}
