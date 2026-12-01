import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS thumbnail channel connects after the scene creates its window', () {
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    expect(plist, contains(r'$(PRODUCT_MODULE_NAME).SceneDelegate'));
    final source = File('ios/Runner/SceneDelegate.swift').readAsStringSync();
    final connection = source.substring(
      source.indexOf('super.scene(scene, willConnectTo:'),
      source.indexOf('override func scene(_ scene: UIScene, openURLContexts'),
    );
    expect(
      connection,
      contains(
        'MediaThumbnailChannel.shared.configure(rootViewController: window?.rootViewController)',
      ),
    );
  });

  test(
    'canonical video presentation derives suffix from encrypted metadata',
    () {
      final source = File(
        'lib/features/media/infrastructure/canonical_media_store.dart',
      ).readAsStringSync();
      expect(
        source,
        contains('SELECT filename FROM media_objects WHERE id=? LIMIT 1'),
      );
      expect(source, contains("name.endsWith('.mov')"));
      expect(source, contains("name.endsWith('.mp4')"));
      expect(source, contains("name.endsWith('.m4v')"));
      expect(source, contains("return '.bin';"));
      expect(source, contains('final file = _presentationFile(id);'));
      expect(
        source,
        isNot(contains("final file = File('\${temporary.path}/\$id.bin');")),
      );
    },
  );
}
