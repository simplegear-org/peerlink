import 'dart:convert';
import 'dart:typed_data';

const String routingAuthorityDescriptorSchema =
    'peerlink_routing_authority_descriptor_v1';

class RoutingAuthorityKey {
  const RoutingAuthorityKey({
    required this.keyId,
    required this.algorithm,
    required this.publicKey,
    required this.notBefore,
    required this.notAfter,
  });

  final String keyId;
  final String algorithm;
  final String publicKey;
  final int notBefore;
  final int notAfter;
}

class VerifiedRoutingAuthorityDescriptor {
  const VerifiedRoutingAuthorityDescriptor({
    required this.authorityId,
    required this.baseUrl,
    required this.keys,
  });

  final String authorityId;
  final Uri baseUrl;
  final List<RoutingAuthorityKey> keys;

  /// Selects the descriptor key referenced by a future TransferTicket.
  ///
  /// Admission of an authority is based on the Push delivery self-check;
  /// descriptor validation only enforces server binding and key lifetime.
  RoutingAuthorityKey keyForTicket(String keyId, {required DateTime at}) {
    RoutingAuthorityKey? key;
    for (final candidate in keys) {
      if (candidate.keyId == keyId) {
        key = candidate;
        break;
      }
    }
    if (key == null ||
        key.notBefore > at.millisecondsSinceEpoch ||
        key.notAfter <= at.millisecondsSinceEpoch) {
      throw const FormatException('Inactive routing ticket key');
    }
    return key;
  }
}

/// Validates a descriptor supplied by a Push that has already passed encrypted
/// delivery self-check. It deliberately has no global/operator trust anchor.
class RoutingAuthorityDescriptorValidator {
  const RoutingAuthorityDescriptorValidator();

  VerifiedRoutingAuthorityDescriptor validate(
    Map<String, dynamic> json, {
    required Uri expectedBaseUrl,
    required DateTime now,
    String? expectedAuthorityId,
  }) {
    if (json['schema'] != routingAuthorityDescriptorSchema) {
      throw const FormatException('Unsupported routing descriptor schema');
    }
    final authorityId = _string(json['authorityId'], 'authorityId', 128);
    if (expectedAuthorityId != null && authorityId != expectedAuthorityId) {
      throw const FormatException('Routing authorityId mismatch');
    }
    final baseUrl = _origin(_string(json['baseUrl'], 'baseUrl', 2048));
    if (baseUrl != _origin(expectedBaseUrl.toString())) {
      throw const FormatException('Routing authority baseUrl mismatch');
    }
    final keysRaw = json['keys'];
    if (keysRaw is! List || keysRaw.isEmpty || keysRaw.length > 3) {
      throw const FormatException('Invalid routing descriptor keys');
    }
    final keys = keysRaw
        .map((value) => _parseKey(value))
        .toList(growable: false);
    if (keys.map((key) => key.keyId).toSet().length != keys.length) {
      throw const FormatException('Duplicate routing descriptor keyId');
    }
    final nowMs = now.millisecondsSinceEpoch;
    if (!keys.any((key) => key.notBefore <= nowMs && nowMs < key.notAfter)) {
      throw const FormatException('Routing descriptor has no active key');
    }
    return VerifiedRoutingAuthorityDescriptor(
      authorityId: authorityId,
      baseUrl: baseUrl,
      keys: keys,
    );
  }

  RoutingAuthorityKey _parseKey(dynamic value) {
    if (value is! Map) throw const FormatException('Invalid routing key');
    final key = RoutingAuthorityKey(
      keyId: _string(value['keyId'], 'keyId', 128),
      algorithm: _string(value['algorithm'], 'algorithm', 64),
      publicKey: _string(value['publicKey'], 'publicKey', 128),
      notBefore: _epoch(value['notBefore'], 'notBefore'),
      notAfter: _epoch(value['notAfter'], 'notAfter'),
    );
    if (key.algorithm != 'Ed25519' || key.notAfter <= key.notBefore) {
      throw const FormatException('Invalid routing key parameters');
    }
    _base64(key.publicKey, expectedLength: 32);
    return key;
  }

  static String _string(dynamic value, String name, int maxLength) {
    final result = value is String ? value.trim() : '';
    if (result.isEmpty || result.length > maxLength) {
      throw FormatException('Invalid $name');
    }
    return result;
  }

  static int _epoch(dynamic value, String name) {
    final result = value is int ? value : int.tryParse(value?.toString() ?? '');
    if (result == null || result <= 0) throw FormatException('Invalid $name');
    return result;
  }

  static Uint8List _base64(String value, {required int expectedLength}) {
    try {
      final bytes = base64Decode(value);
      if (bytes.length != expectedLength) throw const FormatException();
      return Uint8List.fromList(bytes);
    } on FormatException {
      throw const FormatException('Invalid routing descriptor base64 field');
    }
  }

  static Uri _origin(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException('Invalid routing authority baseUrl');
    }
    if (!uri.hasPort) return Uri(scheme: uri.scheme, host: uri.host);
    return Uri(scheme: uri.scheme, host: uri.host, port: uri.port);
  }
}
