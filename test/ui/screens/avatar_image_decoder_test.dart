import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/ui/screens/avatar_image_decoder.dart';

Future<Uint8List> png(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff112233), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return data.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('rejects empty, malformed and oversized input', () async {
    for (final bytes in [
      Uint8List(0),
      Uint8List.fromList([1, 2, 3]),
      Uint8List(AvatarImageDecoder.maxSourceBytes + 1),
    ]) {
      await expectLater(AvatarImageDecoder.decode(bytes), throwsA(anything));
    }
  });
  test('downsamples before crop and preserves aspect ratio', () async {
    final bytes = await png(2400, 1600);
    for (var i = 0; i < 3; i++) {
      final image = await AvatarImageDecoder.decode(bytes);
      expect(image.width, 1280);
      expect(image.height, 853);
      image.dispose();
    }
  });
  test('does not upscale a small source', () async {
    final image = await AvatarImageDecoder.decode(await png(32, 16));
    expect(image.width, 32);
    expect(image.height, 16);
    image.dispose();
  });
}
