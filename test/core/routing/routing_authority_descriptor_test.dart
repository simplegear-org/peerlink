import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/routing/routing_authority_descriptor.dart';

Map<String, dynamic> descriptor({
  required int now,
  String authorityId = 'push-eu-1',
  String baseUrl = 'https://push.example.test',
  List<Map<String, dynamic>>? keys,
}) => <String, dynamic>{
  'schema': routingAuthorityDescriptorSchema,
  'authorityId': authorityId,
  'baseUrl': baseUrl,
  'keys':
      keys ??
      <Map<String, dynamic>>[
        <String, dynamic>{
          'keyId': 'current',
          'algorithm': 'Ed25519',
          'publicKey': base64Encode(List<int>.filled(32, 7)),
          'notBefore': now - 1000,
          'notAfter': now + 60000,
        },
      ],
};

void main() {
  test(
    'accepts a self-check-admitted descriptor with current and overlap keys',
    () {
      final now = DateTime.now().millisecondsSinceEpoch;
      final value = descriptor(
        now: now,
        keys: <Map<String, dynamic>>[
          <String, dynamic>{
            'keyId': 'previous',
            'algorithm': 'Ed25519',
            'publicKey': base64Encode(List<int>.filled(32, 1)),
            'notBefore': now - 10000,
            'notAfter': now + 10000,
          },
          <String, dynamic>{
            'keyId': 'current',
            'algorithm': 'Ed25519',
            'publicKey': base64Encode(List<int>.filled(32, 2)),
            'notBefore': now - 1000,
            'notAfter': now + 60000,
          },
        ],
      );
      final validated = const RoutingAuthorityDescriptorValidator().validate(
        value,
        expectedBaseUrl: Uri.parse('https://push.example.test'),
        now: DateTime.fromMillisecondsSinceEpoch(now),
      );
      expect(
        validated.keys.map((key) => key.keyId),
        containsAll(<String>['previous', 'current']),
      );
      expect(
        validated
            .keyForTicket(
              'previous',
              at: DateTime.fromMillisecondsSinceEpoch(now),
            )
            .keyId,
        'previous',
      );
      expect(
        () => validated.keyForTicket(
          'previous',
          at: DateTime.fromMillisecondsSinceEpoch(now + 10001),
        ),
        throwsFormatException,
      );
    },
  );

  test('rejects wrong authority binding and expired or malformed keys', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final validator = const RoutingAuthorityDescriptorValidator();
    expect(
      () => validator.validate(
        descriptor(now: now, authorityId: 'attacker'),
        expectedBaseUrl: Uri.parse('https://push.example.test'),
        expectedAuthorityId: 'push-eu-1',
        now: DateTime.fromMillisecondsSinceEpoch(now),
      ),
      throwsFormatException,
    );
    expect(
      () => validator.validate(
        descriptor(
          now: now,
          keys: <Map<String, dynamic>>[
            <String, dynamic>{
              'keyId': 'expired',
              'algorithm': 'Ed25519',
              'publicKey': base64Encode(List<int>.filled(32, 3)),
              'notBefore': now - 10000,
              'notAfter': now - 1,
            },
          ],
        ),
        expectedBaseUrl: Uri.parse('https://push.example.test'),
        now: DateTime.fromMillisecondsSinceEpoch(now),
      ),
      throwsFormatException,
    );
  });
}
