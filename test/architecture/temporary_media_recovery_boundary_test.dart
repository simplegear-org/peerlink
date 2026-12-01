// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'stale recovery cannot erase runtime trees or invoke picker-wide cleanup',
    () {
      final source = File(
        'lib/features/media/infrastructure/canonical_media_store.dart',
      ).readAsStringSync();
      final recovery = source.substring(
        source.indexOf('Future<void> _recoverTemporaryRuntime'),
        source.indexOf('Future<bool> _matchesCanonicalCopy'),
      );
      expect(recovery, isNot(contains('recursive: true')));
      expect(recovery, contains('FileLock.exclusive'));
      expect(recovery, contains('_matchesCanonicalCopy(id, entry)'));
      for (final file
          in Directory('lib')
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.dart'))) {
        expect(
          file.readAsStringSync(),
          isNot(contains('clearTemporaryFiles(')),
          reason: file.path,
        );
      }
    },
  );
}
