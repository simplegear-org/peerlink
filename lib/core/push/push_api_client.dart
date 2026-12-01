// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:cryptography/cryptography.dart';

import '../runtime/app_file_logger.dart';
import '../messaging/inbound_execution.dart';
import '../runtime/structured_diagnostic.dart';
import '../security/identity_service.dart';
import '../turn/turn_server_config.dart';

class PushServersMetadata {
  final List<String> bootstrap;
  final List<String> relay;
  final List<String> push;
  final List<TurnServerConfig> turn;

  const PushServersMetadata({
    required this.bootstrap,
    required this.relay,
    required this.push,
    required this.turn,
  });

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'bootstrap': bootstrap,
      'relay': relay,
      'push': push,
      'turn': turn.map((item) => item.toJson()).toList(growable: false),
    };
  }
}

class PushDeliveryOptions {
  final bool standard;
  final bool voip;

  const PushDeliveryOptions({this.standard = true, this.voip = false});
}

class PushAccessPolicySyncResult {
  final bool ok;
  final bool stale;
  final int? policyVersion;
  final String? snapshotHash;

  const PushAccessPolicySyncResult({
    required this.ok,
    required this.stale,
    required this.policyVersion,
    this.snapshotHash,
  });

  factory PushAccessPolicySyncResult.fromJson(Map<String, dynamic> json) {
    final rawVersion = json['policyVersion'];
    final version = rawVersion is int
        ? rawVersion
        : int.tryParse('$rawVersion');
    return PushAccessPolicySyncResult(
      ok: json['ok'] == true,
      stale: json['stale'] == true,
      policyVersion: version,
      snapshotHash: json['snapshotHash']?.toString(),
    );
  }
}

class PushApiClient {
  static const _connectTimeout = Duration(seconds: 10);
  static const Set<String> _allowedPaths = <String>{
    '/devices/register',
    '/devices/unregister',
    '/devices/access-policy',
    '/devices/self-check',
    '/events/push',
  };

  final Duration _requestTimeout;

  PushApiClient({Duration requestTimeout = const Duration(seconds: 20)})
    : _requestTimeout = requestTimeout;

  Future<void> registerDevice({
    required Uri baseUri,
    required IdentityService identity,
    required String userId,
    required String deviceId,
    required String messageToken,
    required String messageProvider,
    String? voipToken,
    required String platform,
    required String appVersion,
    String? bearerToken,
  }) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final requestId = _requestId('register');
    final trimmedAppVersion = appVersion.trim();
    final trimmedVoipToken = (voipToken ?? '').trim();
    final signingPub = base64Encode(identity.signingPublicKey.bytes);
    final identitySchemaVersion = 2;
    final identityNonce = identity.installationId.trim();
    final identityProofPayload =
        'peerlink_identity_binding_v2|$userId|$signingPub|$identityNonce';
    final identityProofSig = await _sign(identity, identityProofPayload);
    final payloadToSign =
        '$requestId|$userId|$deviceId|$messageToken|$messageProvider|'
        '$trimmedVoipToken|$platform|$trimmedAppVersion|'
        '$identitySchemaVersion|$identityNonce|$identityProofSig|$ts';
    final sig = await _sign(identity, payloadToSign);
    await _postJson(baseUri, '/devices/register', <String, dynamic>{
      'id': requestId,
      'from': userId,
      'ts': ts,
      'sig': sig,
      'signingPub': signingPub,
      'userId': userId,
      'deviceId': deviceId,
      'messageToken': messageToken,
      'messageProvider': messageProvider,
      if (trimmedVoipToken.isNotEmpty) 'voipToken': trimmedVoipToken,
      'platform': platform,
      'appVersion': trimmedAppVersion,
      'identitySchemaVersion': identitySchemaVersion,
      'identityNonce': identityNonce,
      'identityProofSig': identityProofSig,
    }, bearerToken: bearerToken);
  }

  Future<void> unregisterDevice({
    required Uri baseUri,
    required IdentityService identity,
    required String userId,
    required String deviceId,
    required String token,
    String? bearerToken,
  }) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final requestId = _requestId('unregister');
    final payloadToSign = '$requestId|$userId|$deviceId|$token|$ts';
    final sig = await _sign(identity, payloadToSign);
    final signingPub = base64Encode(identity.signingPublicKey.bytes);
    await _postJson(baseUri, '/devices/unregister', <String, dynamic>{
      'id': requestId,
      'from': userId,
      'ts': ts,
      'sig': sig,
      'signingPub': signingPub,
      'userId': userId,
      'deviceId': deviceId,
      'token': token,
    }, bearerToken: bearerToken);
  }

  Future<void> requestEncryptedSelfCheck({
    required Uri baseUri,
    required IdentityService identity,
    required String token,
    required String messageProvider,
    required String checkId,
    required String ephemeralPublicKey,
    required String ciphertext,
    required int expiresAt,
    String? bearerToken,
  }) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final requestId = _requestId('self-check');
    final provider = messageProvider.trim().toLowerCase();
    final payloadToSign =
        '$requestId|${identity.nodeId}|${identity.deviceId}|'
        '$token|$provider|$checkId|$ephemeralPublicKey|$ciphertext|$expiresAt|$ts';
    final sig = await _sign(identity, payloadToSign);
    await _postJson(baseUri, '/devices/self-check', <String, dynamic>{
      'id': requestId,
      'from': identity.nodeId,
      'ts': ts,
      'sig': sig,
      'signingPub': base64Encode(identity.signingPublicKey.bytes),
      'userId': identity.nodeId,
      'deviceId': identity.deviceId,
      'token': token,
      'messageProvider': provider,
      'checkId': checkId,
      'ephemeralPublicKey': ephemeralPublicKey,
      'ciphertext': ciphertext,
      'expiresAt': expiresAt,
    }, bearerToken: bearerToken);
  }

  Future<PushAccessPolicySyncResult> syncAccessPolicy({
    required Uri baseUri,
    required IdentityService identity,
    required String userId,
    required bool allowMessagesOnlyFromContacts,
    required List<String> contactPeerIds,
    required List<String> blockedPeerIds,
    required List<String> mutedMessagePeerIds,
    required List<String> mutedMessageGroupIds,
    required List<String> mutedCallPeerIds,
    required List<String> mutedCallGroupIds,
    required int policyVersion,
    required String updatedAt,
    required String snapshotHash,
    String? bearerToken,
  }) async {
    final normalizedUserId = userId.trim();
    if (normalizedUserId.isEmpty) {
      return const PushAccessPolicySyncResult(
        ok: false,
        stale: false,
        policyVersion: null,
      );
    }
    final contacts = _normalizePeerIdList(contactPeerIds);
    final blocked = _normalizePeerIdList(blockedPeerIds);
    final mutedMessages = _normalizePeerIdList(mutedMessagePeerIds);
    final mutedMessageGroups = _normalizePeerIdList(mutedMessageGroupIds);
    final mutedCalls = _normalizePeerIdList(mutedCallPeerIds);
    final mutedCallGroups = _normalizePeerIdList(mutedCallGroupIds);
    final normalizedUpdatedAt = updatedAt.trim();
    final normalizedHash = snapshotHash.trim();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final requestId = _requestId('policy');
    final payloadToSign =
        '$requestId|$normalizedUserId|$normalizedUserId|'
        '$allowMessagesOnlyFromContacts|${jsonEncode(contacts)}|'
        '${jsonEncode(blocked)}|$policyVersion|$normalizedUpdatedAt|'
        '$normalizedHash|2|${jsonEncode(mutedMessages)}|'
        '${jsonEncode(mutedMessageGroups)}|${jsonEncode(mutedCalls)}|'
        '${jsonEncode(mutedCallGroups)}|$ts';
    final sig = await _sign(identity, payloadToSign);
    final signingPub = base64Encode(identity.signingPublicKey.bytes);
    final body =
        await _postJson(baseUri, '/devices/access-policy', <String, dynamic>{
          'id': requestId,
          'from': normalizedUserId,
          'ts': ts,
          'sig': sig,
          'signingPub': signingPub,
          'userId': normalizedUserId,
          'allowMessagesOnlyFromContacts': allowMessagesOnlyFromContacts,
          'contactPeerIds': contacts,
          'blockedPeerIds': blocked,
          'policySchemaVersion': 2,
          'mutedMessagePeerIds': mutedMessages,
          'mutedMessageGroupIds': mutedMessageGroups,
          'mutedCallPeerIds': mutedCalls,
          'mutedCallGroupIds': mutedCallGroups,
          'policyVersion': policyVersion,
          'updatedAt': normalizedUpdatedAt,
          'snapshotHash': normalizedHash,
        }, bearerToken: bearerToken);
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('invalid access policy response');
    }
    return PushAccessPolicySyncResult.fromJson(decoded);
  }

  Future<void> sendPushEvent({
    required Uri baseUri,
    required IdentityService identity,
    required String senderUserId,
    required List<String> recipientUserIds,
    required Map<String, dynamic> payload,
    Map<String, dynamic>? notification,
    PushDeliveryOptions delivery = const PushDeliveryOptions(),
    String? bearerToken,
  }) async {
    final normalizedSenderUserId = senderUserId.trim();
    if (normalizedSenderUserId.isEmpty) {
      return;
    }
    if (recipientUserIds.isEmpty) {
      return;
    }
    final normalizedRecipients =
        recipientUserIds
            .map((item) => item.trim())
            .where((item) => item.isNotEmpty && item != normalizedSenderUserId)
            .toSet()
            .toList(growable: false)
          ..sort();
    if (normalizedRecipients.isEmpty) {
      return;
    }
    final ts = DateTime.now().millisecondsSinceEpoch;
    final requestId = _requestId('push');
    final normalizedPayload = _normalizeJsonMap(payload);
    if (normalizedPayload.isEmpty) {
      return;
    }
    final transportPayload = _encodePushPayloadForTransport(normalizedPayload);
    if (transportPayload.isEmpty) {
      return;
    }
    final normalizedNotification = _normalizeNotification(notification);
    final sig = await _sign(
      identity,
      _pushEventSignaturePayload(
        requestId: requestId,
        senderUserId: normalizedSenderUserId,
        recipients: normalizedRecipients,
        payload: transportPayload,
        notification: normalizedNotification,
        delivery: delivery,
        ts: ts,
      ),
    );
    final signingPub = base64Encode(identity.signingPublicKey.bytes);
    final requestPayload = <String, dynamic>{
      'id': requestId,
      'from': normalizedSenderUserId,
      'ts': ts,
      'sig': sig,
      'signingPub': signingPub,
      'senderUserId': normalizedSenderUserId,
      'recipientUserIds': normalizedRecipients,
      'payload': transportPayload,
      'delivery': <String, dynamic>{
        'standard': delivery.standard,
        'voip': delivery.voip,
      },
      if (normalizedNotification?.isNotEmpty ?? false)
        'notification': normalizedNotification,
    };
    await _postJson(
      baseUri,
      '/events/push',
      requestPayload,
      bearerToken: bearerToken,
    );
  }

  String _pushEventSignaturePayload({
    required String requestId,
    required String senderUserId,
    required List<String> recipients,
    required Map<String, dynamic> payload,
    required Map<String, dynamic>? notification,
    required PushDeliveryOptions delivery,
    required int ts,
  }) {
    final recipientsPart = recipients.join(',');
    final payloadPart = jsonEncode(_sortJsonValue(payload));
    final notificationPart = jsonEncode(
      notification ?? const <String, dynamic>{},
    );
    return '$requestId|$senderUserId|$recipientsPart|$payloadPart|'
        '$notificationPart|${delivery.standard}|${delivery.voip}|$ts';
  }

  Future<String> _postJson(
    Uri baseUri,
    String path,
    Map<String, dynamic> payload, {
    String? bearerToken,
  }) async {
    if (!_allowedPaths.contains(path)) {
      throw ArgumentError.value(path, 'path', 'unsupported push endpoint');
    }
    final execution = InboundExecution.current;
    execution?.check(network: true);
    final uri = baseUri.resolve(path);
    _logOutgoingPush(uri: uri, path: path, payload: payload);
    final client = HttpClient();
    final detach = execution?.cancellation.listen(
      () => client.close(force: true),
    );
    try {
      final request = await client
          .postUrl(uri)
          .timeout(
            execution?.networkTimeout(_connectTimeout) ?? _connectTimeout,
          );
      execution?.check(network: true);
      request.headers.contentType = ContentType.json;
      final normalizedBearer = bearerToken?.trim();
      if (normalizedBearer != null && normalizedBearer.isNotEmpty) {
        request.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer $normalizedBearer',
        );
      }
      request.write(jsonEncode(payload));
      Future<String> readResponse() async {
        final response = await request.close();
        final body = await utf8.decodeStream(response);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HttpException(
            'push api status=${response.statusCode} path=$path',
            uri: uri,
          );
        }
        return body;
      }

      return await AppFileLogger.context.trace(
        DiagnosticEventCode.pushHttpResponse,
        DiagnosticComponent.runtime,
        DiagnosticStage.read,
        () {
          final timeout =
              execution?.networkTimeout(_requestTimeout) ?? _requestTimeout;
          return readResponse().timeout(timeout);
        },
      );
    } finally {
      detach?.call();
      client.close(force: true);
    }
  }

  Future<String> _sign(IdentityService identity, String payload) async {
    final signature = await Ed25519().sign(
      utf8.encode(payload),
      keyPair: identity.signingKeyPair,
    );
    return base64Encode(signature.bytes);
  }

  Map<String, dynamic> _normalizeJsonMap(Map<String, dynamic> input) {
    final normalized = <String, dynamic>{};
    input.forEach((key, value) {
      final trimmedKey = key.trim();
      if (trimmedKey.isEmpty || value == null) {
        return;
      }
      normalized[trimmedKey] = _normalizeJsonValue(value);
    });
    return Map<String, dynamic>.from(_sortJsonValue(normalized) as Map);
  }

  Map<String, dynamic>? _normalizeNotification(Map<String, dynamic>? input) {
    if (input == null) {
      return null;
    }
    final title = _normalizeShortString(input['title'], maxLength: 128);
    final body = _normalizeShortString(input['body'], maxLength: 512);
    if (title == null && body == null) {
      return null;
    }
    final normalized = <String, dynamic>{};
    if (title != null) {
      normalized['title'] = title;
    }
    if (body != null) {
      normalized['body'] = body;
    }
    return normalized;
  }

  List<String> _normalizePeerIdList(List<String> input) {
    final normalized = input
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty && item.length <= 128)
        .toSet()
        .toList(growable: false);
    return normalized..sort();
  }

  String? _normalizeShortString(dynamic value, {required int maxLength}) {
    if (value == null) {
      return null;
    }
    final normalized = value.toString().trim();
    if (normalized.isEmpty) {
      return null;
    }
    return normalized.length > maxLength
        ? normalized.substring(0, maxLength)
        : normalized;
  }

  Map<String, dynamic> _encodePushPayloadForTransport(
    Map<String, dynamic> payload,
  ) {
    final encoded = <String, dynamic>{};
    payload.forEach((key, value) {
      final transportValue = _encodePushPayloadValueForTransport(value);
      if (transportValue == null) {
        return;
      }
      encoded[key] = transportValue;
    });
    return encoded;
  }

  dynamic _encodePushPayloadValueForTransport(dynamic value) {
    if (value == null) {
      return null;
    }
    if (value is String) {
      return value;
    }
    if (value is num || value is bool) {
      return value.toString();
    }
    if (value is Map || value is List) {
      return jsonEncode(_sortJsonValue(value));
    }
    return value.toString();
  }

  dynamic _normalizeJsonValue(dynamic value) {
    if (value == null) {
      return null;
    }
    if (value is Map) {
      return _normalizeJsonMap(
        value.map(
          (key, item) => MapEntry(key.toString(), _normalizeJsonValue(item)),
        ),
      );
    }
    if (value is Iterable) {
      return value.map(_normalizeJsonValue).toList(growable: false);
    }
    if (value is num || value is bool || value is String) {
      return value;
    }
    if (value is TurnServerConfig) {
      return _normalizeJsonValue(value.toJson());
    }
    return value.toString();
  }

  dynamic _sortJsonValue(dynamic value) {
    if (value is Map) {
      final keys = value.keys.map((item) => item.toString()).toList()..sort();
      final sorted = <String, dynamic>{};
      for (final key in keys) {
        sorted[key] = _sortJsonValue(value[key]);
      }
      return sorted;
    }
    if (value is List) {
      return value.map(_sortJsonValue).toList(growable: false);
    }
    return value;
  }

  String _requestId(String prefix) {
    final now = DateTime.now().microsecondsSinceEpoch;
    final random = now.toRadixString(16).substring(0, 8);
    return 'push:$prefix:$now:$random';
  }

  void _logOutgoingPush({
    required Uri uri,
    required String path,
    required Map<String, dynamic> payload,
  }) {
    // Push payloads may contain FCM/APNs tokens, signed metadata and user
    // content. Diagnostics must expose only schema-level information.
    final fields = payload.keys.toList(growable: false)..sort();
    final summary =
        'path=$path host=${uri.host} fields=${fields.join(',')} '
        'payloadBytes=${utf8.encode(jsonEncode(payload)).length}';
    developer.log('[push][outgoing] $summary', name: 'PushApiClient');
    AppFileLogger.log('[push][outgoing] $summary', name: 'PushApiClient');
  }
}
