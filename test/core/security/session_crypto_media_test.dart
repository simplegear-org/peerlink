// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/signature_service.dart';

void main() {
  test(
    'large blob signatures remain Ed25519 compatible outside UI isolate',
    () async {
      final algorithm = Ed25519();
      final pair = await algorithm.newKeyPair();
      final public = await pair.extractPublicKey();
      final payload = Uint8List(1024 * 1024)..[0] = 41;
      final service = SignatureService();
      final signature = await service.sign(payload, pair);
      expect(
        await algorithm.verify(
          payload,
          signature: Signature(signature, publicKey: public),
        ),
        true,
      );
      expect(await service.verify(payload, signature, public), true);
      payload[0] ^= 1;
      expect(await service.verify(payload, signature, public), false);
    },
  );
  for (final size in [31, 256 * 1024 - 1, 256 * 1024, 4 * 1024 * 1024]) {
    test(
      'direct media AES-GCM preserves framing and authentication: $size',
      () async {
        final crypto = SessionCrypto();
        final key = SecretKey(List.filled(32, 23));
        final bytes = Uint8List.fromList(List.generate(size, (i) => i % 251));
        var ticks = 0;
        final timer = Timer.periodic(
          const Duration(milliseconds: 1),
          (_) => ticks++,
        );
        try {
          final encrypted = await crypto.encrypt(bytes, key);
          expect(encrypted.length, size + 28);
          // Independent algorithm verifies the unchanged nonce/cipher/MAC wire layout.
          final clear = await AesGcm.with256bits().decrypt(
            SecretBox(
              Uint8List.sublistView(encrypted, 12, encrypted.length - 16),
              nonce: Uint8List.sublistView(encrypted, 0, 12),
              mac: Mac(Uint8List.sublistView(encrypted, encrypted.length - 16)),
            ),
            secretKey: key,
          );
          expect(clear, bytes);
          expect(await crypto.decrypt(encrypted, key), bytes);
          encrypted[12] ^= 1;
          await expectLater(
            crypto.decrypt(encrypted, key),
            throwsA(isA<SecretBoxAuthenticationError>()),
          );
          if (size >= 4 * 1024 * 1024) expect(ticks, greaterThan(0));
        } finally {
          timer.cancel();
        }
      },
    );
  }
}
