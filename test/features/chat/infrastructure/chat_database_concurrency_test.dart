import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';

Future<void> _writeFromBackgroundIsolate(String directory) async {
  final database = ChatDatabase.plaintextForTesting(directory: directory);
  try {
    await database.customSelect('SELECT 1').get();
    for (var index = 0; index < 80; index += 1) {
      await database.upsertMessage(_message('background-$index'));
      await database.upsertChatSummary('peer', _summary('background-$index'));
    }
  } finally {
    await database.close();
  }
}

Future<void> _runBackgroundWriter(String directory) {
  return Isolate.run(() => _writeFromBackgroundIsolate(directory));
}

Map<String, dynamic> _message(String id) => <String, dynamic>{
  'id': id,
  'peerId': 'peer',
  'timestamp': DateTime.utc(2026, 10, 3).toIso8601String(),
  'text': id,
};

Map<String, dynamic> _summary(String name) => <String, dynamic>{
  'peerId': 'peer',
  'name': name,
  'unreadCount': 1,
  'messagesLoaded': false,
  'hasMoreMessages': true,
};

void main() {
  test('idle background closes and reopens the existing chat database', () async {
    final root = await Directory.systemTemp.createTemp('chat-quiesce-');
    try {
      await ChatDatabaseService.initializePlaintextForTesting(
        directory: root.path,
      );
      final entered = Completer<void>();
      final resume = Completer<void>();
      final write = ChatDatabaseService.runWithRecovery(
        (db) async {
          await db.upsertMessage(_message('preserved'));
          entered.complete();
          await resume.future;
          return db.countMessages('peer');
        },
        operation: 'quiesce-test',
      );
      await entered.future;
      await ChatDatabaseService.setCloseWhenIdle(true);
      expect(ChatDatabaseService.hasOpenConnection, isTrue);
      expect(ChatDatabaseService.activeOperationCount, 1);
      resume.complete();
      expect(await write, 1);
      expect(ChatDatabaseService.hasOpenConnection, isFalse);
      expect(ChatDatabaseService.isInitialized, isTrue);
      expect(
        await ChatDatabaseService.runWithRecovery(
          (db) => db.countMessages('peer'),
          operation: 'background-read',
        ),
        1,
      );
      expect(ChatDatabaseService.hasOpenConnection, isFalse);
      await ChatDatabaseService.setCloseWhenIdle(false);
      expect(
        await ChatDatabaseService.runWithRecovery(
          (db) => db.countMessages('peer'),
          operation: 'resume',
        ),
        1,
      );
      expect(ChatDatabaseService.hasOpenConnection, isTrue);
      await ChatDatabaseService.setCloseWhenIdle(true);
      final file = File('${root.path}/peerlink_chat.sqlite');
      await file.delete();
      await expectLater(
        ChatDatabaseService.runWithRecovery(
          (db) => db.countMessages('peer'),
          operation: 'missing-existing',
        ),
        throwsStateError,
      );
      expect(await file.exists(), isFalse);
    } finally {
      await ChatDatabaseService.resetForTesting();
      await root.delete(recursive: true);
    }
  });

  test('target scope probe stays bounded', () async {
    final root = await Directory.systemTemp.createTemp(
      'peerlink-target-scope-',
    );
    final db = ChatDatabase.plaintextForTesting(directory: root.path);
    try {
      await db.customSelect('SELECT 1').get();
      await db.upsertMessage({..._message('target'), 'peerId': 'actual'});
      expect(
        await db.messageIdBelongsToAnotherConversation('target', 'expected'),
        isTrue,
      );
      expect(
        await db.messageIdBelongsToAnotherConversation('target', 'actual'),
        isFalse,
      );
      expect(
        await db.messageIdBelongsToAnotherConversation('absent', 'expected'),
        isFalse,
      );
      // Old entries are outside the bounded diagnostic window.
      for (var index = 0; index < 257; index++) {
        await db.upsertMessage(_message('new-$index'));
      }
      expect(
        await db.messageIdBelongsToAnotherConversation('target', 'expected'),
        isFalse,
      );
    } finally {
      await db.close();
      await root.delete(recursive: true);
    }
  });

  test(
    'WAL connections safely serialize foreground and background writers',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-sqlite-wal-',
      );
      final directory = Directory('${root.path}/sqlite');
      final foreground = ChatDatabase.plaintextForTesting(
        directory: directory.path,
      );

      try {
        await foreground.customSelect('SELECT 1').get();
        final journalMode = await foreground
            .customSelect('PRAGMA journal_mode')
            .getSingle();
        final busyTimeout = await foreground
            .customSelect('PRAGMA busy_timeout')
            .getSingle();
        expect(journalMode.read<String>('journal_mode').toLowerCase(), 'wal');
        expect(busyTimeout.read<int>('timeout'), 5000);

        await Future.wait(<Future<void>>[
          _runBackgroundWriter(directory.path),
          () async {
            for (var index = 0; index < 80; index += 1) {
              await foreground.upsertMessage(_message('foreground-$index'));
              await foreground.upsertChatSummary(
                'peer',
                _summary('foreground-$index'),
              );
            }
          }(),
        ]);

        expect(await foreground.countMessages('peer'), 160);
        final messages = await foreground.getMessagesAsJson('peer');
        expect(
          messages.map((message) => message['id']).toSet(),
          hasLength(160),
        );
        expect(await foreground.getChatSummaryAsJson('peer'), isNotNull);
      } finally {
        await foreground.close();
        await root.delete(recursive: true);
      }
    },
  );
}
