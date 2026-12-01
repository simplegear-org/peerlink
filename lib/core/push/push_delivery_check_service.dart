// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';

import '../runtime/app_file_logger.dart';
import '../runtime/storage_service.dart';
import '../security/identity_service.dart';
import '../security/session_crypto.dart';
import 'push_api_client.dart';

/// Owns one-time, opaque push loopback checks. It never emits UI state.
final class PushDeliveryCheckService {
  static const _pendingKey = 'push_delivery_checks.v1';
  static const _ttl = Duration(minutes: 2);

  PushDeliveryCheckService({
    required this.identity,
    required this.storage,
    required this.api,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final IdentityService identity;
  final StorageService storage;
  final PushApiClient api;
  final DateTime Function() _now;
  final SessionCrypto _crypto = SessionCrypto();
  final X25519 _x25519 = X25519();

  Future<void> request({
    required Uri server,
    required String token,
    required String provider,
    String? bearerToken,
  }) async {
    final challenge = Uint8List.fromList(
      List<int>.generate(32, (_) => Random.secure().nextInt(256)),
    );
    final checkId = base64Url.encode(
      List<int>.generate(18, (_) => Random.secure().nextInt(256)),
    );
    final expiresAt = _now().add(_ttl).millisecondsSinceEpoch;
    final ephemeral = await _x25519.newKeyPair();
    final ephemeralPublic = await ephemeral.extractPublicKey();
    final shared = await _crypto.deriveSharedKey(
      ephemeral,
      identity.agreementPublicKey,
    );
    final ciphertext = await _crypto.encrypt(challenge, shared);
    await _savePending(
      checkId: checkId,
      digest: sha256.convert(challenge).toString(),
      expiresAt: expiresAt,
      origin: server.origin,
    );
    await api.requestEncryptedSelfCheck(
      baseUri: server,
      identity: identity,
      token: token,
      messageProvider: provider,
      checkId: checkId,
      ephemeralPublicKey: base64Encode(ephemeralPublic.bytes),
      ciphertext: base64Encode(ciphertext),
      expiresAt: expiresAt,
      bearerToken: bearerToken,
    );
  }

  Future<bool> consume(Map<String, dynamic> data) async {
    if (data['type']?.toString() != 'push_self_check_v1') return false;
    final checkId = data['checkId']?.toString() ?? '';
    final pending = _pending()[checkId];
    if (pending == null) {
      _logRejected('pending_not_found');
      await _removePending(checkId);
      return true;
    }
    if (_now().millisecondsSinceEpoch > pending.expiresAt) {
      _logRejected('pending_expired', origin: pending.origin);
      await _removePending(checkId);
      return true;
    }
    try {
      final publicKey = SimplePublicKey(
        base64Decode(data['ephemeralPublicKey']?.toString() ?? ''),
        type: KeyPairType.x25519,
      );
      final shared = await _crypto.deriveSharedKey(
        identity.agreementKeyPair,
        publicKey,
      );
      final plaintext = await _crypto.decrypt(
        Uint8List.fromList(base64Decode(data['ciphertext']?.toString() ?? '')),
        shared,
      );
      if (sha256.convert(plaintext).toString() == pending.digest) {
        await storage.getSettings().put(
          'push_delivery_verified.${pending.origin}',
          _now().millisecondsSinceEpoch,
        );
        AppFileLogger.log(
          '[push_delivery_check] verified origin=${pending.origin}',
          diagnostic: true,
        );
      } else {
        _logRejected('challenge_mismatch', origin: pending.origin);
      }
    } catch (_) {
      _logRejected('invalid_payload', origin: pending.origin);
    } finally {
      await _removePending(checkId);
    }
    return true;
  }

  void _logRejected(String reason, {String? origin}) {
    final originSuffix = origin == null || origin.isEmpty
        ? ''
        : ' origin=$origin';
    AppFileLogger.log(
      '[push_delivery_check] rejected reason=$reason$originSuffix',
      diagnostic: true,
    );
  }

  Map<String, _PendingCheck> _pending() {
    final raw = storage.getSettings().get(_pendingKey);
    if (raw is! String) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return decoded.map(
        (key, value) => MapEntry(key.toString(), _PendingCheck.fromJson(value)),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> _savePending({
    required String checkId,
    required String digest,
    required int expiresAt,
    required String origin,
  }) async {
    final current = _pending()
      ..removeWhere(
        (_, value) => value.expiresAt < _now().millisecondsSinceEpoch,
      );
    current[checkId] = _PendingCheck(
      digest: digest,
      expiresAt: expiresAt,
      origin: origin,
    );
    await storage.getSettings().put(_pendingKey, jsonEncode(current));
  }

  Future<void> _removePending(String checkId) async {
    final current = _pending()..remove(checkId);
    await storage.getSettings().put(_pendingKey, jsonEncode(current));
  }
}

final class _PendingCheck {
  const _PendingCheck({
    required this.digest,
    required this.expiresAt,
    required this.origin,
  });
  final String digest;
  final int expiresAt;
  final String origin;
  factory _PendingCheck.fromJson(Object? raw) {
    final map = raw is Map ? raw : const {};
    return _PendingCheck(
      digest: map['digest']?.toString() ?? '',
      expiresAt: int.tryParse(map['expiresAt'].toString()) ?? 0,
      origin: map['origin']?.toString() ?? '',
    );
  }
  Map<String, dynamic> toJson() => {
    'digest': digest,
    'expiresAt': expiresAt,
    'origin': origin,
  };
}
