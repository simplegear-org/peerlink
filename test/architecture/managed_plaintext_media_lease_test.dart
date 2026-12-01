import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('voice capture and fallback video use canonical writable leases', () {
    final voice = File(
      'lib/ui/screens/chat_screen_audio_actions.dart',
    ).readAsStringSync();
    final video = File(
      'lib/ui/screens/media_viewer_view.dart',
    ).readAsStringSync();
    final store = File(
      'lib/features/media/infrastructure/canonical_media_store.dart',
    ).readAsStringSync();
    expect(voice, contains("createWritableMedia(extension: '.m4a')"));
    expect(voice, isNot(contains('Directory.systemTemp.path')));
    expect(video, contains("createWritableMedia(extension: '.mp4')"));
    expect(video, isNot(contains("createTemp('peerlink-media-')")));
    expect(
      store,
      contains("File('\${_temporary!.path}/\$filename\$extension')"),
    );
  });
}
