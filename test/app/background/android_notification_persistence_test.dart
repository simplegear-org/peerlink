import 'dart:io';

import 'package:test/test.dart';

void main() {
  String source(String path) => File(path).readAsStringSync();

  test(
    'Android notification follows durable persistence and opens local chat',
    () {
      final repository = source(
        'lib/features/chat/infrastructure/chat_repository.dart',
      );
      final inbound = source(
        'lib/features/chat/application/chat_inbound_service.dart',
      );
      final activity = source(
        'android/app/src/main/kotlin/org/simplegear/peerlinkapp/MainActivity.kt',
      );
      final coordinator = source(
        'lib/app/deep_links/app_deep_link_coordinator.dart',
      );
      final app = source('lib/ui/ui_app.dart');

      expect(
        repository.indexOf('await persistChatSummary(chat)'),
        lessThan(repository.indexOf('_logFirstMessagePersisted()')),
      );
      expect(
        inbound.indexOf('await appendMessage(msg.peerId, message)'),
        lessThan(inbound.indexOf('await showMessageNotification(')),
      );
      expect(activity, contains('messageNotificationChatIdExtra'));
      expect(activity, contains('.authority("chat")'));
      expect(coordinator, contains("uri.host == 'chat'"));
      expect(app, contains('_chatController.chats.containsKey(chatId)'));
      expect(app, contains('await _chatController.ensureChatLoaded(chatId)'));
    },
  );
}
