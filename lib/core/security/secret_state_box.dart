// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';

/// Never attach secret JSON or parser excerpts to a persistence exception.
Map<String, dynamic> decodeSecretState(String raw) {
  dynamic decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    throw StateError('Invalid platform group secret state');
  }
  if (decoded is! Map<String, dynamic>) {
    throw StateError('Invalid platform group secret state');
  }
  return decoded;
}

/// Synchronous current-key projection with durable protected mutations.
/// Production uses canonical SQLCipher, never plaintext application files.
abstract interface class SecretStateBox {
  Iterable<String> get keys;
  dynamic get(String key);
  Future<dynamic> readLatest(String key);
  Future<void> put(String key, dynamic value);
  Future<void> putAll(Map<String, dynamic> values);
  Future<void> delete(String key);
  Future<void> clear();
}

/// Optional compare-and-set capability under the existing secret mutation
/// lease. A mismatch must not write, and must fail before delivery is ACKed.
abstract interface class AtomicSecretStateBox {
  Future<void> compareAndPutAll(
    Map<String, dynamic> expected,
    Map<String, dynamic> values,
  );
}

/// Indexed canonical history. Legacy ciphertext has no version, so callers may
/// request a fixed-size candidate window and must authenticate every attempt.
abstract interface class HistoricalSecretStateBox {
  Future<({String keyBase64, int version})?> readCurrent(String groupId);
  Future<String?> readVersion(String groupId, int version);
  Future<List<String>> readCandidates(String groupId, {int limit = 8});
}
