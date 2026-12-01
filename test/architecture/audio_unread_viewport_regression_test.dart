import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'canonical presentation retains recognized audio container suffixes',
    () {
      final source = File(
        'lib/features/media/infrastructure/canonical_media_store.dart',
      ).readAsStringSync();
      expect(source, contains("name.endsWith('.m4a')"));
      expect(source, contains("name.endsWith('.aac')"));
    },
  );
  test('audio playback errors do not falsely mark local media missing', () {
    final source = File(
      'lib/ui/widgets/message_bubble_audio_preview.dart',
    ).readAsStringSync();
    expect(source, contains('audio playback failed category='));
    expect(
      source,
      isNot(contains('if (mounted) setState(() => _hasLocalFile = false);')),
    );
  });
  test('initial unread viewport aligns to divider rather than message row', () {
    final source = File(
      'lib/ui/screens/chat_screen_scroll_coordinator.dart',
    ).readAsStringSync();
    final initial = source
        .split('void scheduleInitialViewport()')
        .last
        .split('Future<bool> scrollToInitialUnread')
        .first;
    expect(initial, contains('scrollToInitialUnread(unreadMessageId)'));
    expect(initial, isNot(contains('canMarkRead = await jumpToMessage(')));
  });
}
