// SPDX-License-Identifier: MPL-2.0
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('macOS window registers thumbnails on its own Flutter controller', () {
    final source = File(
      'macos/Runner/MainFlutterWindow.swift',
    ).readAsStringSync();
    final registration = source.indexOf(
      'MediaThumbnailChannel.shared.configure(rootViewController: flutterViewController)',
    );
    expect(
      registration,
      greaterThan(
        source.indexOf('self.contentViewController = flutterViewController'),
      ),
    );
    expect(registration, lessThan(source.indexOf('super.awakeFromNib()')));
  });
}
