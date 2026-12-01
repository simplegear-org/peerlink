// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

import 'package:peerlink/core/security/secret_store.dart';

/// Synthetic secrets only, outside the migration root. Never a platform adapter.
class FileFixtureSecrets implements SecretStore {
  FileFixtureSecrets(this.file);
  final File file;

  Map<String, dynamic> _read() => file.existsSync()
      ? jsonDecode(file.readAsStringSync()) as Map<String, dynamic>
      : <String, dynamic>{};

  void _save(Map<String, dynamic> values) {
    final stage = File('${file.path}.stage');
    stage.writeAsStringSync(jsonEncode(values), flush: true);
    stage.renameSync(file.path);
  }

  @override
  Future<String?> read(String key) async => _read()[key] as String?;
  @override
  Future<void> write(String key, String value) async =>
      _save(_read()..[key] = value);
  @override
  Future<void> delete(String key) async => _save(_read()..remove(key));
}
