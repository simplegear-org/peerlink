// SPDX-License-Identifier: MPL-2.0
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/media_gallery_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('peerlink/media_gallery/methods');
  const service = MediaGalleryService();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'each explicit save reaches the native writer even with the same name',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      for (var i = 0; i < 2; i++) {
        await service.saveMedia(
          filePath: '/runtime/image.jpg',
          fileName: 'image.jpg',
        );
      }
      expect(calls, hasLength(2));
      for (final call in calls) {
        expect(call.method, 'saveMedia');
        expect(call.arguments, {
          'filePath': '/runtime/image.jpg',
          'fileName': 'image.jpg',
        });
      }
    },
  );

  test('native permission and save errors propagate to the caller', () async {
    for (final code in ['permission_denied', 'save_failed']) {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: code),
      );
      await expectLater(
        service.saveMedia(
          filePath: '/runtime/image.jpg',
          fileName: 'image.jpg',
        ),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', code)),
      );
    }
  });
}
