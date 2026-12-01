// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';

class _Store implements GroupKeyStore {
  final data = <String, dynamic>{};
  @override
  Iterable<String> get keys => data.keys;
  @override
  dynamic get(String key) => data[key];
  @override
  Future<void> put(String key, dynamic value) async => data[key] = value;
  @override
  Future<void> putAll(Map<String, dynamic> values) async => data.addAll(values);
  @override
  Future<void> delete(String key) async => data.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('secure text carries captured version and legacy remains readable', () async {
    final keys = GroupKeyService(_Store());
    await keys.ensureGroupKey('group:1');
    final crypto = GroupMessageCryptoService(
      groupKeyService: keys,
      securePayloadPrefix: 'GROUP:',
    );
    final encoded = (await crypto.encryptGroupText(
      groupId: 'group:1',
      plainText: 'hello',
    ))!;
    final payload = jsonDecode(encoded.substring(6)) as Map;
    expect(payload['keyVersion'], 1);
    expect(await crypto.decryptGroupText(encoded), 'hello');
    payload.remove('keyVersion');
    expect(await crypto.decryptGroupText('GROUP:${jsonEncode(payload)}'), 'hello');
  });
  for (final mode in [
    'success',
    'missing_key',
    'wrong_key',
    'invalid_envelope',
  ]) {
    test(
      'group decrypt classifies $mode with safe correlation and failed sink',
      () async {
        final senderKeys = GroupKeyService(_Store());
        final encodedKey = await senderKeys.ensureGroupKey('PRIVATE_GROUP');
        final sender = GroupMessageCryptoService(
          groupKeyService: senderKeys,
          securePayloadPrefix: 'GROUP:',
        );
        final ciphertext = (await sender.encryptGroupText(
          groupId: 'PRIVATE_GROUP',
          plainText: 'PRIVATE_PLAINTEXT',
        ))!;
        final receiverKeys = GroupKeyService(_Store());
        if (mode == 'success') {
          await receiverKeys.applyIncomingGroupKey(
            groupId: 'PRIVATE_GROUP',
            groupKeyBase64: encodedKey,
            keyVersion: 1,
          );
        } else if (mode == 'wrong_key') {
          await receiverKeys.ensureGroupKey('PRIVATE_GROUP');
        }
        final receiver = GroupMessageCryptoService(
          groupKeyService: receiverKeys,
          securePayloadPrefix: 'GROUP:',
        );
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: lines.add,
          file: (_) => throw StateError('PRIVATE_SINK'),
          enabled: (_) => true,
        ).context();
        final result = await context.run(
          () => receiver.decryptGroupText(
            mode == 'invalid_envelope'
                ? 'GROUP:{"groupId":"PRIVATE_GROUP"}'
                : ciphertext,
          ),
        );
        expect(result, mode == 'success' ? 'PRIVATE_PLAINTEXT' : null);
        final records = lines.map((line) => jsonDecode(line) as Map).toList();
        final finalEvent = records.last;
        expect(finalEvent['checkpoint'], 'group_text_decrypt');
        expect(finalEvent['operation_id'], context.operationId);
        expect(finalEvent['reason_code'], switch (mode) {
          'success' => 'none',
          'missing_key' => 'group_key_unavailable',
          'wrong_key' => 'authentication_failure',
          _ => 'invalid_envelope',
        });
        expect(lines.join(), isNot(contains('PRIVATE')));
        expect(lines.join(), isNot(contains(encodedKey)));
        expect(lines.join(), isNot(contains(ciphertext)));
      },
    );
  }
}
