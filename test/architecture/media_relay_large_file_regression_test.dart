import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('canonical relay import no longer rejects files over 8 MiB', () {
    final source = File(
      'lib/features/media/infrastructure/canonical_media_store.dart',
    ).readAsStringSync();
    final method = source
        .split('Future<String> saveBytes(')
        .last
        .split('Future<String> saveFile(')
        .first;
    expect(
      method,
      isNot(contains('Use streaming file import for large media')),
    );
    expect(method, contains('await saveFile('));
    expect(method, contains('await stage.delete()'));
  });

  test(
    'video player diagnostic is categorical and cleanup follows dispose',
    () {
      final source = File(
        'lib/ui/screens/media_viewer_view.dart',
      ).readAsStringSync();
      expect(source, contains('category=\$category'));
      expect(source, contains('await controller.dispose()'));
      expect(source, isNot(contains('video init failed messageId=')));
    },
  );
}
