// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

import 'group_key_service.dart';
import 'group_key_version_hint.dart';

class MissingGroupBlobKey extends StateError implements DiagnosticFailure {
  MissingGroupBlobKey(this.version) : super('Group blob key is unavailable');
  final int version;
  @override
  DiagnosticReason get diagnosticReason => DiagnosticReason.groupKeyUnavailable;
  static const _transferStatusPrefix = 'Ожидание ключа группы v';
  String get transferStatus => '$_transferStatusPrefix$version';

  static int? versionForStatus(String? status) {
    if (status == null || !status.startsWith(_transferStatusPrefix)) {
      return null;
    }
    return parseGroupKeyVersionHint(
      int.tryParse(status.substring(_transferStatusPrefix.length)),
    );
  }
}

class GroupMessageCryptoService {
  static const List<int> _groupMediaCipherMagicV2 = <int>[
    0x50,
    0x4C,
    0x47,
    0x32,
  ]; // PLG2

  static const List<int> _groupMediaCipherMagicV3 = <int>[
    0x50,
    0x4C,
    0x47,
    0x33,
  ];

  final GroupKeyService groupKeyService;
  final bool writeVersionedBlobs;
  final Future<void> Function(String, int)? onMissingBlobKey;
  final String securePayloadPrefix;
  final Cipher _groupCipher = AesGcm.with256bits();

  GroupMessageCryptoService({
    required this.groupKeyService,
    required this.securePayloadPrefix,
    this.writeVersionedBlobs = false,
    this.onMissingBlobKey,
  });

  Future<String?> encryptGroupText({
    required String groupId,
    required String plainText,
  }) async {
    final pair = await groupKeyService.loadCurrentKeyPair(groupId);
    if (pair == null || pair.keyBase64.isEmpty) {
      return null;
    }
    final keyBase64 = pair.keyBase64;
    final keyBytes = base64Decode(keyBase64);
    if (keyBytes.length != 32) {
      return null;
    }
    final secretKey = SecretKey(keyBytes);
    final nonce = _groupCipher.newNonce();
    final clear = Uint8List.fromList(utf8.encode(plainText));
    final secretBox = await _groupCipher.encrypt(
      clear,
      secretKey: secretKey,
      nonce: nonce,
    );
    final payload = <String, dynamic>{
      'v': 1,
      'groupId': groupId,
      if (parseGroupKeyVersionHint(pair.version) != null)
        'keyVersion': pair.version,
      'nonce': base64Encode(secretBox.nonce),
      'cipher': base64Encode(secretBox.cipherText),
      'mac': base64Encode(secretBox.mac.bytes),
    };
    return '$securePayloadPrefix${jsonEncode(payload)}';
  }

  Future<String?> decryptGroupText(String text) async {
    var failureReason = DiagnosticReason.invalidEnvelope;
    final context = AppFileLogger.context;
    return context.trace(
      DiagnosticEventCode.messageDecrypt,
      DiagnosticComponent.chat,
      DiagnosticStage.decrypt,
      () async {
        if (!text.startsWith(securePayloadPrefix)) {
          return null;
        }
        final payloadText = text.substring(securePayloadPrefix.length);
        Map<String, dynamic> payload;
        try {
          final decoded = jsonDecode(payloadText);
          if (decoded is! Map<String, dynamic>) {
            return null;
          }
          payload = decoded;
        } catch (_) {
          return null;
        }
        final groupId = (payload['groupId'] as String? ?? '').trim();
        if (groupId.isEmpty) {
          return null;
        }
        final nonceRaw = payload['nonce'] as String?;
        final cipherRaw = payload['cipher'] as String?;
        final macRaw = payload['mac'] as String?;
        if (nonceRaw == null || cipherRaw == null || macRaw == null) {
          return null;
        }
        final secretBox = SecretBox(
          base64Decode(cipherRaw),
          nonce: base64Decode(nonceRaw),
          mac: Mac(base64Decode(macRaw)),
        );
        final candidates = await context.trace(
          DiagnosticEventCode.messageDecrypt,
          DiagnosticComponent.chat,
          DiagnosticStage.read,
          () async {
            final version = parseGroupKeyVersionHint(payload['keyVersion']);
            final preferred = version == null
                ? null
                : await groupKeyService.loadKey(groupId, version);
            final legacy = await groupKeyService.decryptionCandidates(groupId);
            // AEAD still authenticates the bytes; a hint is not authority.
            return preferred == null
                ? legacy
                : <String>{preferred, ...legacy}.take(8).toList();
          },
          checkpoint: DiagnosticCheckpoint.groupKeyCandidates,
          outcome: (keys) => keys.isEmpty
              ? DiagnosticResult.deferred
              : DiagnosticResult.success,
          reason: (keys) => keys.isEmpty
              ? DiagnosticReason.groupKeyUnavailable
              : DiagnosticReason.none,
        );
        if (candidates.length > 8) {
          throw StateError('Group decryption candidates exceed bound');
        }
        context.event(
          DiagnosticEventCode.messageDecrypt,
          DiagnosticComponent.chat,
          DiagnosticStage.validation,
          candidates.isEmpty
              ? DiagnosticResult.deferred
              : DiagnosticResult.success,
          checkpoint: DiagnosticCheckpoint.groupKeyCandidates,
          reason: candidates.isEmpty
              ? DiagnosticReason.groupKeyUnavailable
              : DiagnosticReason.none,
          count: candidates.length,
        );
        failureReason = candidates.isEmpty
            ? DiagnosticReason.groupKeyUnavailable
            : DiagnosticReason.authenticationFailure;
        for (final key in candidates) {
          try {
            final clear = await _groupCipher.decrypt(
              secretBox,
              secretKey: SecretKey(base64Decode(key)),
            );
            return utf8.decode(clear);
          } on SecretBoxAuthenticationError {
            // Only an authenticated AEAD result is accepted; at most eight keys.
          }
        }
        return null;
      },
      outcome: (value) => value == null || value.isEmpty
          ? DiagnosticResult.deferred
          : DiagnosticResult.success,
      reason: (value) => value == null || value.isEmpty
          ? failureReason
          : DiagnosticReason.none,
      checkpoint: DiagnosticCheckpoint.groupTextDecrypt,
    );
  }

  Future<Uint8List?> encryptGroupBytes({
    required String groupId,
    required Uint8List plainBytes,
  }) async {
    final pair = await groupKeyService.loadCurrentKeyPair(groupId);
    if (pair == null || pair.keyBase64.isEmpty) return null;
    final keyBase64 = pair.keyBase64;
    final version = writeVersionedBlobs ? pair.version : null;
    if (writeVersionedBlobs && parseGroupKeyVersionHint(version) == null) {
      return null;
    }
    if (plainBytes.length >= 256 * 1024) {
      final plainData = TransferableTypedData.fromList(<Uint8List>[plainBytes]);
      final encryptedData = await Isolate.run(() async {
        final encrypted = await _encryptGroupBytesIsolate(
          groupId: groupId,
          keyBase64: keyBase64,
          keyVersion: version,
          plainBytes: plainData.materialize().asUint8List(),
        );
        return encrypted == null
            ? null
            : TransferableTypedData.fromList(<Uint8List>[encrypted]);
      });
      return encryptedData?.materialize().asUint8List();
    }
    return _encryptGroupBytesIsolate(
      groupId: groupId,
      keyBase64: keyBase64,
      keyVersion: version,
      plainBytes: plainBytes,
    );
  }

  Future<Uint8List?> decryptGroupBytes({
    required String groupId,
    required Uint8List encryptedBytes,
  }) async {
    final versioned = _hasBlobMagic(encryptedBytes, _groupMediaCipherMagicV3);
    final version = versioned ? _readVersionedBlobEpoch(encryptedBytes) : null;
    if (versioned && version == null) return null;
    final keys = await AppFileLogger.context.trace(
      DiagnosticEventCode.messageDecrypt,
      DiagnosticComponent.chat,
      DiagnosticStage.read,
      () async {
        if (version == null) {
          return groupKeyService.decryptionCandidates(groupId);
        }
        final key = await groupKeyService.loadKey(groupId, version);
        return key == null ? <String>[] : <String>[key];
      },
      checkpoint: DiagnosticCheckpoint.groupKeyCandidates,
      outcome: (keys) =>
          keys.isEmpty ? DiagnosticResult.deferred : DiagnosticResult.success,
      reason: (keys) => keys.isEmpty
          ? DiagnosticReason.groupKeyUnavailable
          : DiagnosticReason.none,
    );
    if (encryptedBytes.length >= 256 * 1024) {
      final encryptedData = TransferableTypedData.fromList(<Uint8List>[
        encryptedBytes,
      ]);
      final decryptedData = await _decryptLargeBlob(
        groupId,
        keys,
        encryptedData,
      );
      return decryptedData?.materialize().asUint8List();
    }
    return _decryptGroupBytesWithCandidates(
      groupId: groupId,
      keys: keys,
      encryptedBytes: encryptedBytes,
    );
  }

  Future<Uint8List> decodeGroupBlobBytes({
    required String groupId,
    required Uint8List encryptedBytes,
  }) async {
    final decrypted = await decryptGroupBytes(
      groupId: groupId,
      encryptedBytes: encryptedBytes,
    );
    if (decrypted != null) return decrypted;
    if (_hasBlobMagic(encryptedBytes, _groupMediaCipherMagicV3)) {
      final version = _readVersionedBlobEpoch(encryptedBytes);
      if (version != null &&
          await groupKeyService.loadKey(groupId, version) == null) {
        await onMissingBlobKey?.call(groupId, version);
        throw MissingGroupBlobKey(version);
      }
    }
    // These blob paths also carry historical unencrypted control JSON. Retain
    // that compatibility, but never import recognized ciphertext as plaintext.
    if (_hasBlobMagic(encryptedBytes, _groupMediaCipherMagicV2) ||
        _hasBlobMagic(encryptedBytes, _groupMediaCipherMagicV3)) {
      throw StateError('Group historical key unavailable');
    }
    try {
      final decoded = jsonDecode(utf8.decode(encryptedBytes));
      if (decoded is Map &&
          (decoded.containsKey('cipher') || decoded.containsKey('mac'))) {
        throw StateError('Group historical key unavailable');
      }
    } on FormatException {
      throw StateError('Invalid group blob');
    }
    return encryptedBytes;
  }
}

bool _hasBlobMagic(Uint8List bytes, List<int> magic) =>
    bytes.length >= magic.length &&
    List.generate(magic.length, (i) => bytes[i]).join(',') == magic.join(',');

Future<TransferableTypedData?> _decryptLargeBlob(
  String groupId,
  List<String> keys,
  TransferableTypedData data,
) => Isolate.run(() async {
  final clear = await _decryptGroupBytesWithCandidates(
    groupId: groupId,
    keys: keys,
    encryptedBytes: data.materialize().asUint8List(),
  );
  return clear == null ? null : TransferableTypedData.fromList([clear]);
});

int? _readVersionedBlobEpoch(Uint8List bytes) {
  if (bytes.length < 16) return null;
  final data = ByteData.sublistView(bytes);
  // Read as two unsigned words to reject out-of-range values before combining.
  final high = data.getUint32(8, Endian.big);
  final low = data.getUint32(12, Endian.big);
  if (high > 0x1fffff) return null;
  return parseGroupKeyVersionHint(high * 0x100000000 + low);
}

List<int> _versionedBlobAad(String groupId, int version) =>
    utf8.encode(jsonEncode(['PLG3', groupId, version]));

Future<Uint8List?> _decryptGroupBytesWithCandidates({
  required String groupId,
  required List<String> keys,
  required Uint8List encryptedBytes,
}) async {
  for (final key in keys.take(8)) {
    try {
      final clear = await _decryptGroupBytesIsolate(
        groupId: groupId,
        keyBase64: key,
        encryptedBytes: encryptedBytes,
      );
      if (clear != null) return clear;
    } on SecretBoxAuthenticationError {
      // Bounded legacy version selection; never inspect unauthenticated text.
    }
  }
  return null;
}

Future<Uint8List?> _encryptGroupBytesIsolate({
  required String groupId,
  required String keyBase64,
  required int? keyVersion,
  required Uint8List plainBytes,
}) async {
  final keyBytes = base64Decode(keyBase64);
  if (keyBytes.length != 32) {
    return null;
  }
  final cipher = AesGcm.with256bits();
  final secretKey = SecretKey(keyBytes);
  final nonce = cipher.newNonce();
  final secretBox = await cipher.encrypt(
    plainBytes,
    secretKey: secretKey,
    nonce: nonce,
    aad: keyVersion == null
        ? const <int>[]
        : _versionedBlobAad(groupId, keyVersion),
  );
  final groupIdBytes = Uint8List.fromList(utf8.encode(groupId));
  final nonceBytes = Uint8List.fromList(secretBox.nonce);
  final macBytes = Uint8List.fromList(secretBox.mac.bytes);
  final cipherBytes = Uint8List.fromList(secretBox.cipherText);
  if (groupIdBytes.length > 0xFFFF ||
      nonceBytes.length > 0xFF ||
      macBytes.length > 0xFF) {
    return null;
  }

  final magic = keyVersion == null
      ? GroupMessageCryptoService._groupMediaCipherMagicV2
      : GroupMessageCryptoService._groupMediaCipherMagicV3;
  final totalLength =
      magic.length +
      (keyVersion == null ? 0 : 8) +
      1 +
      1 +
      2 +
      groupIdBytes.length +
      nonceBytes.length +
      macBytes.length +
      cipherBytes.length;
  final packed = Uint8List(totalLength);
  final data = ByteData.sublistView(packed);
  var offset = 0;
  for (final byte in magic) {
    packed[offset++] = byte;
  }
  packed[offset++] = nonceBytes.length;
  packed[offset++] = macBytes.length;
  data.setUint16(offset, groupIdBytes.length, Endian.big);
  offset += 2;
  if (keyVersion != null) {
    data.setUint64(offset, keyVersion, Endian.big);
    offset += 8;
  }
  packed.setRange(offset, offset + groupIdBytes.length, groupIdBytes);
  offset += groupIdBytes.length;
  packed.setRange(offset, offset + nonceBytes.length, nonceBytes);
  offset += nonceBytes.length;
  packed.setRange(offset, offset + macBytes.length, macBytes);
  offset += macBytes.length;
  packed.setRange(offset, offset + cipherBytes.length, cipherBytes);
  return packed;
}

Future<Uint8List?> _decryptGroupBytesIsolate({
  required String groupId,
  required String keyBase64,
  required Uint8List encryptedBytes,
}) async {
  final keyBytes = base64Decode(keyBase64);
  if (keyBytes.length != 32) {
    return null;
  }
  final cipher = AesGcm.with256bits();
  final secretKey = SecretKey(keyBytes);

  final versioned = _hasBlobMagic(
    encryptedBytes,
    GroupMessageCryptoService._groupMediaCipherMagicV3,
  );
  if (versioned) {
    final version = _readVersionedBlobEpoch(encryptedBytes);
    if (version == null) return null;
    final data = ByteData.sublistView(encryptedBytes);
    final nonceLen = encryptedBytes[4];
    final macLen = encryptedBytes[5];
    final groupLen = data.getUint16(6, Endian.big);
    final groupEnd = 16 + groupLen;
    final nonceEnd = groupEnd + nonceLen;
    final macEnd = nonceEnd + macLen;
    if (nonceLen != 12 || macLen != 16 || macEnd > encryptedBytes.length) {
      return null;
    }
    final actualGroup = utf8.decode(
      encryptedBytes.sublist(16, groupEnd),
      allowMalformed: true,
    );
    if (actualGroup != groupId) return null;
    final box = SecretBox(
      encryptedBytes.sublist(macEnd),
      nonce: encryptedBytes.sublist(groupEnd, nonceEnd),
      mac: Mac(encryptedBytes.sublist(nonceEnd, macEnd)),
    );
    final clear = await cipher.decrypt(
      box,
      secretKey: secretKey,
      aad: _versionedBlobAad(groupId, version),
    );
    return Uint8List.fromList(clear);
  }

  if (encryptedBytes.length >=
      GroupMessageCryptoService._groupMediaCipherMagicV2.length +
          1 +
          1 +
          2 +
          1) {
    var magicMatch = true;
    for (
      var i = 0;
      i < GroupMessageCryptoService._groupMediaCipherMagicV2.length;
      i++
    ) {
      if (encryptedBytes[i] !=
          GroupMessageCryptoService._groupMediaCipherMagicV2[i]) {
        magicMatch = false;
        break;
      }
    }
    if (magicMatch) {
      var offset = GroupMessageCryptoService._groupMediaCipherMagicV2.length;
      final nonceLen = encryptedBytes[offset++];
      final macLen = encryptedBytes[offset++];
      final data = ByteData.sublistView(encryptedBytes);
      final groupIdLen = data.getUint16(offset, Endian.big);
      offset += 2;
      final minLength =
          GroupMessageCryptoService._groupMediaCipherMagicV2.length +
          1 +
          1 +
          2 +
          groupIdLen +
          nonceLen +
          macLen;
      if (encryptedBytes.length > minLength) {
        final groupIdEnd = offset + groupIdLen;
        if (groupIdEnd <= encryptedBytes.length) {
          final payloadGroupId = utf8.decode(
            encryptedBytes.sublist(offset, groupIdEnd),
            allowMalformed: true,
          );
          if (payloadGroupId == groupId) {
            offset = groupIdEnd;
            final nonceEnd = offset + nonceLen;
            final macEnd = nonceEnd + macLen;
            if (macEnd <= encryptedBytes.length) {
              final nonce = encryptedBytes.sublist(offset, nonceEnd);
              final macBytes = encryptedBytes.sublist(nonceEnd, macEnd);
              final payloadCipher = encryptedBytes.sublist(macEnd);
              if (payloadCipher.isNotEmpty) {
                final secretBox = SecretBox(
                  payloadCipher,
                  nonce: nonce,
                  mac: Mac(macBytes),
                );
                final clear = await cipher.decrypt(
                  secretBox,
                  secretKey: secretKey,
                );
                return Uint8List.fromList(clear);
              }
            }
          }
        }
      }
    }
  }

  Map<String, dynamic> payload;
  try {
    final decoded = jsonDecode(utf8.decode(encryptedBytes));
    if (decoded is Map<String, dynamic>) {
      payload = decoded;
    } else if (decoded is Map) {
      payload = Map<String, dynamic>.from(decoded);
    } else {
      return null;
    }
  } catch (_) {
    return null;
  }

  final payloadGroupId = (payload['groupId'] as String? ?? '').trim();
  if (payloadGroupId != groupId) {
    return null;
  }
  final nonceRaw = payload['nonce'] as String?;
  final cipherRaw = payload['cipher'] as String?;
  final macRaw = payload['mac'] as String?;
  if (nonceRaw == null || cipherRaw == null || macRaw == null) {
    return null;
  }

  final secretBox = SecretBox(
    base64Decode(cipherRaw),
    nonce: base64Decode(nonceRaw),
    mac: Mac(base64Decode(macRaw)),
  );
  final clear = await cipher.decrypt(secretBox, secretKey: secretKey);
  return Uint8List.fromList(clear);
}
