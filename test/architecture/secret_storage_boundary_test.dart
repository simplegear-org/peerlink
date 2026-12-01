import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'runtime secret owners cannot reach mutable persistence or fallback',
    () {
      for (final name in [
        'secret_store.dart',
        'identity_key_store.dart',
        'session_manager.dart',
        'group_key_service.dart',
        'secret_state_box.dart',
      ]) {
        final source = File('lib/core/security/$name').readAsStringSync();
        expect(
          source,
          isNot(contains('application_persistence.dart')),
          reason: name,
        );
        expect(
          source,
          isNot(contains('secure_storage_wrapper.dart')),
          reason: name,
        );
        expect(source, isNot(contains("import 'dart:io'")), reason: name);
        expect(
          source,
          isNot(contains('ApplicationPersistence.')),
          reason: name,
        );
      }
      final adapter = File(
        'lib/core/security/secret_store.dart',
      ).readAsStringSync();
      expect(adapter, isNot(contains('catch')));
      expect(adapter, isNot(contains('static final')));
      final files = File(
        'lib/core/runtime/application_persistence.dart',
      ).readAsStringSync();
      expect(files, isNot(contains('FlutterSecureStorage')));
      expect(files, isNot(contains('SecretStore')));
      expect(files, isNot(contains('readLegacyBox')));
    },
  );
}
