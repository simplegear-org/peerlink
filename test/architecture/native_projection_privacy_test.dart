import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('private Android callback projections use the protected adapter', () {
    for (final root in [
      'android/app/src/main/kotlin',
      'plugins/peerlink_message_notifications/android/src/main/java',
    ]) {
      for (final file in Directory(
        root,
      ).listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.java') && !file.path.endsWith('.kt')) {
          continue;
        }
        expect(
          file.readAsStringSync(),
          isNot(contains('getSharedPreferences(')),
          reason: file.path,
        );
      }
    }
  });

  test('UIScene configures the existing native policy owner', () {
    final scene = File('ios/Runner/SceneDelegate.swift').readAsStringSync();
    expect(scene, contains('AccessControlChannel.shared.configure('));
    final app = File('ios/Runner/AppDelegate.swift').readAsStringSync();
    final channel = app
        .split('final class AccessControlChannel')
        .last
        .split('final class DeepLinkChannel')
        .first;
    expect(channel, contains('projection.read()'));
    expect(channel, contains('projection.write(peers)'));
    expect(channel, isNot(contains('UserDefaults.standard.set(peers')));
  });

  test('scoped Firebase override ships with the public source mirror', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec, contains('path: third_party/firebase_messaging'));
    expect(
      File('tool/public_mirror/client/include.txt').readAsStringSync(),
      contains('third_party/firebase_messaging'),
    );
    expect(File('third_party/firebase_messaging/LICENSE').existsSync(), isTrue);
  });
}
