import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_history_load_coordinator.dart';
import 'package:peerlink/features/chat/application/chat_message_feed_read_model.dart';
import 'package:peerlink/features/chat/application/chat_summary_service.dart';
import 'package:peerlink/features/chat/application/chat_file_transfer_coordinator.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';

class _Storage extends Fake implements StorageService {}

class _Keys extends Fake implements GroupKeyService {}

class _Repository extends Fake implements ChatRepository {
  List<Message> persisted = [];
  int pageReads = 0;
  bool failPage = false;

  @override
  Future<int?> messageOffsetFromNewest(String peerId, String messageId) async {
    final offset = persisted.reversed.toList().indexWhere(
      (message) => message.id == messageId,
    );
    return offset < 0 ? null : offset;
  }

  @override
  Future<List<Message>> readOlderMessages(
    String peerId,
    int offset,
    int limit,
  ) async {
    pageReads++;
    if (failPage) throw const FileSystemException('private test path');
    return persisted.reversed
        .skip(offset)
        .take(limit)
        .toList()
        .reversed
        .toList();
  }
}

class _Transfer extends Fake implements ChatFileTransferCoordinator {}

class _Summaries extends Fake implements ChatSummaryService {
  @override
  String Function()? get localPeerIdProvider =>
      () => 'self';

  @override
  bool isGroupDeleted(String peerId) => false;

  @override
  void applyGroupMeta(Chat chat) {}
}

class _Store extends Fake implements ChatSummaryStore {
  List<Map<String, dynamic>> rows = [];
  bool fail = false;

  @override
  Future<List<Map<String, dynamic>>> loadAll() async {
    if (fail) {
      throw StateError('synthetic read failure');
    }
    return rows;
  }

  @override
  Future<Map<String, dynamic>?> get(String peerId) async =>
      rows.where((row) => row['peerId'] == peerId).singleOrNull;
}

const _groupId = 'group:fixture';

Message _message(String id, DateTime at) =>
    Message(id: id, peerId: _groupId, text: id, incoming: true, timestamp: at);

void main() {
  test(
    'reconciliation brings independently committed messages into an open group feed',
    () async {
      final old = _message('old', DateTime.utc(2026, 1, 1));
      final olderPage = _message('older-page', DateTime.utc(2025, 12, 31));
      final newer = _message('new', DateTime.utc(2026, 1, 3));
      final loaded = Chat(
        peerId: _groupId,
        name: 'Group',
        isGroup: true,
        unreadCount: 1,
        messagesLoaded: true,
        previewMessage: old,
      )..messages.add(old);
      final chats = <String, Chat>{_groupId: loaded};
      final repository = _Repository()..persisted = [olderPage, old, newer];
      final store = _Store()
        ..rows = [
          {
            'peerId': _groupId,
            'name': 'Group',
            'unreadCount': 2,
            'lastMessage': newer.toSummaryJson(),
          },
          {'peerId': 'new-peer', 'name': 'New', 'unreadCount': 1},
        ];
      final notifications = <String>[];
      final updates = StreamController<String>.broadcast(sync: true);
      addTearDown(updates.close);
      final feed = ChatMessageFeedReadModel(
        chat: loaded,
        messageUpdates: updates.stream,
        isMessageVisible: (_) => true,
      );
      addTearDown(feed.dispose);
      var persists = 0;
      final coordinator = ChatHistoryLoadCoordinator(
        storage: _Storage(),
        groupKeyService: _Keys(),
        chatRepository: repository,
        chatSummaryStore: store,
        chatSummaryService: _Summaries(),
        fileTransferCoordinator: _Transfer(),
        chats: chats,
        ensureChat: (id) =>
            chats.putIfAbsent(id, () => Chat(peerId: id, name: id)),
        contactNameFor: (id, {fallback}) => fallback ?? id,
        persistChatSummary: (_) async {
          persists++;
        },
        deleteManagedMediaForMessage: (_) async {},
        syncBadgeCount: () {},
        notifyMessageUpdated: (id) {
          notifications.add(id);
          updates.add(id);
        },
        resumeInterruptedIncomingMediaForChat: (_, {required reason}) async {},
        resumePendingOutgoingRelayMedia: ({required reason}) async {},
        ensureThumbnail: (_) async => null,
      );

      await coordinator.reconcileExternalSummaries();
      expect(identical(chats[_groupId], loaded), isTrue);
      expect(loaded.messages, [same(old), same(newer)]);
      expect(feed.orderedMessageIds.value, ['old', 'new']);
      expect(feed.messageForId('new').value, same(newer));
      expect(loaded.messagesLoaded, isTrue);
      expect(loaded.name, 'Group');
      expect(loaded.unreadCount, 2);
      expect(loaded.lastMessage?.id, 'new');
      expect(chats['new-peer']?.unreadCount, 1);
      expect(notifications, ['', _groupId]);
      expect(persists, 0);

      await coordinator.reconcileExternalSummaries();
      expect(feed.orderedMessageIds.value, ['old', 'new']);
      expect(repository.pageReads, 1);
      expect(notifications, ['', _groupId, '']);

      final late = _message('late', DateTime.utc(2026, 1, 2));
      repository.persisted.insert(2, late);
      store.rows.first['unreadCount'] = 3;
      final export = <String>[];
      final diagnostic = DiagnosticLogger(
        console: (_) {},
        file: export.add,
        enabled: (_) => true,
      ).context();
      repository.failPage = true;
      await expectLater(
        diagnostic.run(
          () => coordinator.reconcileExternalSummaries(groupId: _groupId),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(feed.orderedMessageIds.value, ['old', 'new']);
      expect(loaded.unreadCount, 2);
      final historyEvents = export
          .map((line) => jsonDecode(line) as Map<String, dynamic>)
          .where(
            (event) => event['checkpoint'] == 'chat_open_history_reconcile',
          );
      expect(historyEvents.map((event) => event['result']), [
        'start',
        'failed',
      ]);
      expect(historyEvents.last['event_code'], 'CHAT_SUMMARY_RECONCILE');
      expect(historyEvents.last['reason_code'], 'storage_unavailable');
      expect(
        historyEvents.map((event) => event['operation_id']).toSet(),
        hasLength(1),
      );
      expect(export.join(), isNot(contains('private test path')));
      expect(export.join(), isNot(contains(_groupId)));

      repository.failPage = false;
      await coordinator.reconcileExternalSummaries(groupId: _groupId);
      expect(feed.orderedMessageIds.value, ['old', 'late', 'new']);
      expect(feed.messageForId('old').value, same(old));
      expect(loaded.unreadCount, 3);
      expect(notifications, ['', _groupId, '', _groupId]);

      store.fail = true;
      await expectLater(
        coordinator.reconcileExternalSummaries(),
        throwsStateError,
      );
      expect(loaded.unreadCount, 3);
      expect(notifications, ['', _groupId, '', _groupId]);
      expect(persists, 0);
    },
  );
}
