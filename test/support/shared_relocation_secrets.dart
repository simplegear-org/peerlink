// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'package:peerlink/core/security/secret_store.dart';

/// Deterministic TEST-ONLY material, reconstructed independently per worker.
/// Never exports keys in fixtures, files, arguments, environment or logs.
class SharedRelocationFixtureSecrets implements SecretStore {
  final values = <String, String>{
    'peerlink.database.key.v1': 'a' * 64,
    'peerlink.media.key.v1': base64Encode(List.generate(32, (i) => i)),
  };
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}
