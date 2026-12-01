// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';

/// PLM1: magic(4), random nonce(12), plaintext length(u64), chunk size(u32).
/// Each bounded chunk has a GCM tag. Header + object ID + chunk index are AAD.
/// Empty objects still have one authenticated empty chunk. Length is exact:
/// truncation, appended data, chunk reordering and object substitution fail.
class EncryptedMediaFormat {
  static const chunkSize = 1024 * 1024;
  static const legacyChunkSize = 64 * 1024;
  static const headerSize = 28;

  static String randomId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static Future<String> encrypt({
    String? source,
    Uint8List? sourceBytes,
    required String destination,
    required String objectId,
    required List<int> key,
    bool nativeCrypto = false,
    int chunkBytes = chunkSize,
  }) async {
    if ((source == null) == (sourceBytes == null)) {
      throw ArgumentError('Exactly one media source required');
    }
    final input = source == null ? null : await File(source).open();
    RandomAccessFile? output;
    final digest = _DigestSink();
    final hash = sha256.startChunkedConversion(digest);
    try {
      if (chunkBytes != chunkSize && chunkBytes != legacyChunkSize) {
        throw const FormatException('Invalid chunk size');
      }
      final size = sourceBytes?.length ?? await input!.length();
      final count = max(1, (size + chunkBytes - 1) ~/ chunkBytes);
      if (count > 0xffffffff) throw StateError('Media exceeds format limit');
      final cipher = nativeCrypto
          ? FlutterAesGcm(
              secretKeyLength: 32,
              enableFallback: false,
              channelPolicy: const CryptographyChannelPolicy(
                minLength: 0,
                maxLength: 2 * chunkSize,
              ),
            )
          : AesGcm.with256bits();
      final header = Uint8List(headerSize);
      header.setRange(0, 4, ascii.encode('PLM1'));
      header.setRange(4, 16, cipher.newNonce());
      ByteData.sublistView(header)
        ..setUint64(16, size)
        ..setUint32(24, chunkBytes);
      output = await File(destination).open(mode: FileMode.write);
      await output.writeFrom(header);
      for (var index = 0; index < count; index++) {
        final length = min(chunkBytes, size - index * chunkBytes);
        final bytes = sourceBytes == null
            ? await _read(input!, length)
            : Uint8List.sublistView(
                sourceBytes,
                index * chunkBytes,
                index * chunkBytes + length,
              );
        hash.add(bytes);
        final box = await cipher.encrypt(
          bytes,
          secretKey: SecretKey(key),
          nonce: _nonce(header, index),
          aad: _aad(header, objectId, index),
        );
        await output.writeFrom(box.cipherText);
        await output.writeFrom(box.mac.bytes);
      }
      if (input != null && await input.position() != await input.length()) {
        throw StateError('Media source changed during import');
      }
      await output.flush();
      hash.close();
      return digest.value!.toString();
    } finally {
      await input?.close();
      await output?.close();
    }
  }

  /// destination=null validates without creating plaintext.
  static Future<String> decrypt({
    required String source,
    String? destination,
    required String objectId,
    required List<int> key,
    bool nativeCrypto = false,
    int? expectedSize,
  }) => _decrypt(
    source: source,
    destination: destination,
    objectId: objectId,
    key: key,
    nativeCrypto: nativeCrypto,
    expectedSize: expectedSize,
  );

  /// Complete authenticated read to bounded RAM; no presentation/temp file.
  /// Bytes are returned only after every chunk/tag and exact length validate.
  static Future<({Uint8List bytes, String digest})> decryptBytes({
    required String source,
    required String objectId,
    required List<int> key,
    required int maxBytes,
    required int expectedSize,
    bool nativeCrypto = false,
  }) async {
    if (maxBytes < 0 || expectedSize < 0 || expectedSize > maxBytes) {
      throw const FormatException('Media memory read exceeds limit');
    }
    Uint8List? bytes;
    var offset = 0;
    final digest = await _decrypt(
      source: source,
      objectId: objectId,
      key: key,
      nativeCrypto: nativeCrypto,
      expectedSize: expectedSize,
      onSize: (size) => bytes = Uint8List(size),
      onChunk: (chunk) {
        bytes!.setRange(offset, offset + chunk.length, chunk);
        offset += chunk.length;
      },
    );
    return (bytes: bytes!, digest: digest);
  }

  static Future<String> _decrypt({
    required String source,
    String? destination,
    required String objectId,
    required List<int> key,
    bool nativeCrypto = false,
    int? expectedSize,
    void Function(int size)? onSize,
    void Function(List<int> chunk)? onChunk,
  }) async {
    final input = await File(source).open();
    RandomAccessFile? output;
    final digest = _DigestSink();
    final hash = sha256.startChunkedConversion(digest);
    try {
      final header = await _read(input, headerSize);
      final data = ByteData.sublistView(header);
      final chunkBytes = data.getUint32(24);
      if (ascii.decode(header.sublist(0, 4)) != 'PLM1' ||
          (chunkBytes != chunkSize && chunkBytes != legacyChunkSize)) {
        throw const FormatException('Invalid encrypted media format');
      }
      final size = data.getUint64(16);
      if (expectedSize != null && size != expectedSize) {
        throw const FormatException('Encrypted media size mismatch');
      }
      final count = max(1, (size + chunkBytes - 1) ~/ chunkBytes);
      if (count > 0xffffffff ||
          await input.length() != headerSize + size + count * 16) {
        throw const FormatException('Invalid encrypted media length');
      }
      onSize?.call(size);
      if (destination != null) {
        output = await File(destination).open(mode: FileMode.write);
      }
      final cipher = nativeCrypto
          ? FlutterAesGcm(
              secretKeyLength: 32,
              enableFallback: false,
              channelPolicy: const CryptographyChannelPolicy(
                minLength: 0,
                maxLength: 2 * chunkSize,
              ),
            )
          : AesGcm.with256bits();
      for (var index = 0; index < count; index++) {
        final bytes = await _read(
          input,
          min(chunkBytes, size - index * chunkBytes),
        );
        final tag = await _read(input, 16);
        final plain = await cipher.decrypt(
          SecretBox(bytes, nonce: _nonce(header, index), mac: Mac(tag)),
          secretKey: SecretKey(key),
          aad: _aad(header, objectId, index),
        );
        hash.add(plain);
        onChunk?.call(plain);
        await output?.writeFrom(plain);
      }
      await output?.flush();
      hash.close();
      return digest.value!.toString();
    } finally {
      await input.close();
      await output?.close();
    }
  }

  static Uint8List _nonce(Uint8List header, int index) {
    final nonce = Uint8List.fromList(header.sublist(4, 16));
    final data = ByteData.sublistView(nonce);
    data.setUint32(8, data.getUint32(8) ^ index);
    return nonce;
  }

  static List<int> _aad(Uint8List header, String id, int index) {
    final counter = Uint8List(4);
    ByteData.sublistView(counter).setUint32(0, index);
    return [...header, ...ascii.encode(id), ...counter];
  }

  static Future<Uint8List> _read(RandomAccessFile file, int length) async {
    final result = Uint8List(length);
    var offset = 0;
    while (offset < length) {
      final count = await file.readInto(result, offset, length);
      if (count == 0) throw const FormatException('Truncated media');
      offset += count;
    }
    return result;
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
