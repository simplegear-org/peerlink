import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:drift/drift.dart' show driftRuntimeOptions;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/badges/app_badge_coordinator.dart';
import 'package:peerlink/app/badges/durable_badge_snapshot.dart';
import 'package:peerlink/app/composition/durable_badge_composition.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:peerlink/core/calls/call_log_entry.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/notification/app_badge_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/chat/application/chat_read_state_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/ui/state/calls_controller.dart';
import 'package:peerlink/ui/widgets/unread_messages_navigation_destination.dart';

class _BadgeService extends AppBadgeService {
  _BadgeService({required super.storage});
  int total = 0;
  int writes = 0;
  @override
  Future<int> syncFromUi({
    required int unreadMessages,
    required int missedCalls,
  }) async {
    writes++;
    return total = unreadMessages + missedCalls;
  }
}

class _StartupBadgeService extends AppBadgeService {
  _StartupBadgeService({required super.storage, this.failure});
  final Object? failure;
  @override
  Future<int> syncFromStorage() async {
    if (failure != null) throw failure!;
    return 7;
  }
}

Map<String, dynamic> _message(String peer, String id, {bool read = false}) =>
    Message(
      id: id,
      peerId: peer,
      text: id,
      incoming: true,
      timestamp: DateTime.utc(2026, 10, 5),
      isRead: read,
    ).toPersistentJson();

CallLogEntry _call(String id) => CallLogEntry(
  id: id,
  peerId: 'peer',
  contactName: 'Peer',
  direction: CallDirection.incoming,
  status: CallLogStatus.missed,
  startedAt: DateTime.utc(2026),
  endedAt: DateTime.utc(2026),
  durationSeconds: 0,
);

Future<void> _backgroundBurst(String directory, String key) async {
  final database = ChatDatabase(directory: directory, encryptionKey: key);
  try {
    await database.upsertMessages(
      List.generate(40, (i) => _message('direct', 'd$i')),
    );
  } finally {
    await database.close();
  }
}

Future<void> _runBurst(String directory, String key) =>
    Isolate.run(() => _backgroundBurst(directory, key));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory root;
  late StorageService storage;
  late ChatDatabase headless;
  const summaries = ChatDatabaseSummaryStore();

  setUp(() async {
    root = await Directory.systemTemp.createTemp('durable-badges-');
    storage = StorageService(rootDirectoryResolver: () async => root);
    await storage.init();
    headless = ChatDatabase(
      directory: '${root.path}/database',
      encryptionKey: ChatDatabaseService.instance.encryptionKey!,
    );
    await headless.customSelect('SELECT 1').get();
  });
  tearDown(() async {
    await headless.close();
    await StorageService.resetForTesting();
    await root.delete(recursive: true);
  });

  Future<DurableBadgeSnapshot> snapshot({
    void Function()? check,
    List<String>? records,
  }) => DurableBadgeComposition.read(
    storage: storage,
    diagnostic: DiagnosticLogger(
      console: (_) {},
      file: (line) => records?.add(line),
      enabled: (_) => true,
    ).context().forProcess(DiagnosticProcessRole.nse),
    check: check ?? () {},
  );

  test(
    'startup badge policy preserves failure and correlated diagnostics',
    () async {
      final records = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: records.add,
        enabled: (_) => true,
      ).context();
      final failure = StateError('Canonical writer is active');
      final unavailable = _StartupBadgeService(
        storage: storage,
        failure: failure,
      );
      await context.run(() async {
        await _StartupBadgeService(
          storage: storage,
        ).syncOnStartup(optional: true);
        await unavailable.syncOnStartup(optional: true);
        await expectLater(
          unavailable.syncOnStartup(optional: false),
          throwsA(same(failure)),
        );
      });
      final events = records.map((line) => jsonDecode(line) as Map).toList();
      expect(events.map((event) => event['result']), [
        'start',
        'success',
        'start',
        'failed',
        'start',
        'failed',
      ]);
      expect(events.map((event) => event['operation_id']).toSet(), {
        context.operationId,
      });
      expect(events.map((event) => event['checkpoint']).toSet(), {
        'badge_startup',
      });
      expect(
        events
            .where((event) => event['result'] == 'failed')
            .map((event) => event['reason_code']),
        everyElement('database_busy'),
      );
      expect(records.join(), isNot(contains('Canonical writer is active')));
    },
  );

  for (final counts in [(0, 0), (3, 0), (0, 2), (5, 2), (12, 3)]) {
    test('protected badge snapshot ${counts.$1}+${counts.$2}', () async {
      await summaries.save('group:one', {'name': 'Group'});
      await headless.upsertMessages(
        List.generate(counts.$1, (i) => _message('group:one', 'm$i')),
      );
      final calls = CallLogRepository(storage: storage);
      for (var i = 0; i < counts.$2; i++) {
        await calls.prepend(_call('c$i'));
      }
      final values = await Future.wait([snapshot(), snapshot()]);
      for (final value in values) {
        expect(value.unread, counts.$1);
        expect(value.missed, counts.$2);
        expect(value.total, counts.$1 + counts.$2);
      }
    });
  }

  test('badge replay/read/delete/seen and restart use durable state', () async {
    await summaries.save('direct', {'name': 'Peer'});
    await summaries.save('group:one', {'name': 'Group'});
    final messages = [
      _message('direct', 'd'),
      _message('group:one', 'g1'),
      _message('group:one', 'g2'),
    ];
    await headless.upsertMessages(messages);
    final calls = CallLogRepository(storage: storage);
    await calls.prepend(_call('a'));
    expect((await snapshot()).total, 4);
    await headless.upsertMessages(messages);
    expect((await snapshot()).total, 4);
    await headless.upsertMessage(_message('direct', 'd', read: true));
    expect((await snapshot()).total, 3);
    await headless.deleteMessagesByIds('group:one', ['g1']);
    expect((await snapshot()).total, 2);
    await headless.upsertMessage(_message('group:one', 'g2', read: true));
    expect((await snapshot()).total, 1);
    await calls.markMissedCallsSeen();
    expect((await snapshot()).total, 0);
    await calls.prepend(_call('late'));
    await StorageService.resetForTesting();
    storage = StorageService(rootDirectoryResolver: () async => root);
    await storage.init();
    expect((await snapshot()).total, 1);
    await CallLogRepository(storage: storage).deleteById('late');
    expect((await snapshot()).total, 0);
  });

  test(
    '200 calls project badge fields within the unchanged snapshot cap',
    () async {
      final calls = CallLogRepository(storage: storage);
      final items = List.generate(
        200,
        (i) => {
          ..._call('call-$i').toJson(),
          'peerId': 'PRIVATE_CANARY_PEER' * 4,
          'contactName': 'PRIVATE_CANARY_NAME' * 30,
        },
      );
      await storage.getCalls().put('items', items);
      // The old whole-record read rejects a legitimate capped history.
      await expectLater(
        storage.readCanonicalSnapshot(
          (db) => CanonicalApplicationState.readSnapshotPath(
            db,
            'peerlink.calls',
            ['items'],
            maxNodes: 4096,
          ),
        ),
        throwsStateError,
      );
      final records = <String>[];
      expect((await snapshot(records: records)).missed, 200);
      expect(
        (await snapshot()).missed,
        await calls.loadMissedCallsBadgeCount(),
      );
      await calls.markMissedCallsSeen();
      expect((await snapshot(records: records)).total, 0);
      // A late persisted missed call stays unseen despite its old timestamp.
      await calls.prepend(_call('late'));
      expect((await snapshot()).missed, 1);
      expect(
        (await snapshot()).missed,
        await calls.loadMissedCallsBadgeCount(),
      );
      final events = records.map((line) => jsonDecode(line) as Map).toList();
      expect(events.where((event) => event['result'] == 'failed'), isEmpty);
      expect(records.join(), isNot(contains('PRIVATE_CANARY')));
      for (final operation
          in events.map((event) => event['operation_id']).toSet()) {
        expect(
          events
              .where((event) => event['operation_id'] == operation)
              .map((event) => event['checkpoint'])
              .toSet(),
          {'badge_snapshot', 'badge_unread', 'badge_missed'},
        );
      }
    },
  );

  test('projected calls retain byte, structure and entry limits', () async {
    final records = <String>[];
    await storage.getCalls().put('items', [
      {..._call('PRIVATE_CANARY' * 6000).toJson()},
    ]);
    await expectLater(snapshot(records: records), throwsStateError);
    expect(records.join(), contains('bounded_state_limit_exceeded'));
    await storage.getCalls().put('items', [
      {
        ..._call('valid').toJson(),
        'status': {'nested': 'PRIVATE_CANARY'},
      },
    ]);
    await expectLater(snapshot(records: records), throwsStateError);
    expect(records.join(), contains('integrity_failure'));
    expect(records.join(), isNot(contains('PRIVATE_CANARY')));
  });

  test(
    'projected mixed history preserves legacy seen-at and seen-ID policy',
    () async {
      final calls = CallLogRepository(storage: storage);
      await storage.getCalls().put(
        'items',
        List.generate(
          200,
          (i) => {
            ..._call('call-$i').toJson(),
            'direction': i % 3 == 0 ? 'outgoing' : 'incoming',
            'status': i % 5 == 0 ? 'completed' : 'missed',
            'endedAt': DateTime.utc(
              2026,
            ).add(Duration(minutes: i)).toIso8601String(),
            'contactName': 'PRIVATE_CANARY_NAME' * 30,
          },
        ),
      );
      await storage.getSettings().put(
        'peerlink.calls.missed_seen_at',
        DateTime.utc(2026).add(const Duration(minutes: 100)).toIso8601String(),
      );
      final expected = Iterable.generate(
        200,
      ).where((i) => i > 100 && i % 3 != 0 && i % 5 != 0).length;
      expect((await snapshot()).missed, expected);
      expect(await calls.loadMissedCallsBadgeCount(), expected);
      await calls.markMissedCallsSeen();
      expect((await snapshot()).missed, 0);
      expect(await calls.loadMissedCallsBadgeCount(), 0);
    },
  );

  test(
    'one query-only WAL snapshot excludes concurrent read/seen commit',
    () async {
      await summaries.save('direct', {'name': 'Peer'});
      await headless.upsertMessage(_message('direct', 'd'));
      await CallLogRepository(storage: storage).prepend(_call('a'));
      final writer = sqlite.sqlite3.open(
        '${root.path}/database/peerlink.sqlite',
      );
      CanonicalDatabase.configure(
        writer,
        ChatDatabaseService.instance.encryptionKey!,
      );
      var checks = 0;
      try {
        final value = await snapshot(
          check: () {
            if (++checks != 3) return;
            writer.execute('BEGIN IMMEDIATE');
            writer.execute(
              "UPDATE chat_messages SET payload_json=json_set(payload_json, '\$.isRead', json('true'))",
            );
            writer.execute(
              "UPDATE application_state_nodes SET value_json='\"completed\"' WHERE box='peerlink.calls' AND path='[\"items\",0,\"status\"]'",
            );
            writer.execute('COMMIT');
          },
        );
        expect(value.total, 2); // Both inputs precede the writer's commit.
        expect((await snapshot()).total, 0);
        await expectLater(
          storage.readCanonicalSnapshot(
            (db) => db.execute('DELETE FROM chat_messages'),
          ),
          throwsA(isA<sqlite.SqliteException>()),
        );
        expect(await headless.countMessages('direct'), 1);
      } finally {
        writer.close();
      }
    },
  );

  test(
    'snapshot classifies calls failure, cancellation and retry without fake zero',
    () async {
      final records = <String>[];
      await storage.getCalls().put('items', 'PRIVATE_CANARY');
      await expectLater(snapshot(records: records), throwsStateError);
      expect(records.join(), contains('badge_missed'));
      expect(records.join(), contains('integrity_failure'));
      expect(records.join(), isNot(contains('PRIVATE_CANARY')));
      await storage.getCalls().put('items', []);
      await expectLater(
        snapshot(
          check: () => throw const InboundStopped(InboundRunStatus.cancelled),
        ),
        throwsA(isA<InboundStopped>()),
      );
      await expectLater(
        snapshot(
          check: () =>
              throw const InboundStopped(InboundRunStatus.deadlineReached),
        ),
        throwsA(isA<InboundStopped>()),
      );
      expect((await snapshot()).total, 0);
    },
  );

  test(
    'unadmitted and oversized state withhold badge and permit safe retry',
    () async {
      final unopened = StorageService(rootDirectoryResolver: () async => root);
      final records = <String>[];
      final diagnostic = DiagnosticLogger(
        console: (_) {},
        file: records.add,
        enabled: (_) => true,
      ).context().forProcess(DiagnosticProcessRole.nse);
      await expectLater(
        DurableBadgeComposition.read(
          storage: unopened,
          diagnostic: diagnostic,
          check: () {},
        ),
        throwsStateError,
      );
      expect(records.join(), contains('storage_unavailable'));
      await storage.getCalls().put(
        'items',
        List.generate(201, (i) => _call('$i').toJson()),
      );
      await expectLater(snapshot(records: records), throwsStateError);
      expect(records.join(), contains('bounded_state_limit_exceeded'));
      await storage.getCalls().put('items', []);
      expect((await snapshot()).total, 0);
    },
  );

  test(
    'snapshot diagnostics correlate stages and tolerate unavailable sinks',
    () async {
      final records = <String>[];
      await snapshot(records: records);
      final events = records
          .where((line) => line.startsWith('{'))
          .map((line) => jsonDecode(line) as Map)
          .toList();
      expect(events, hasLength(6));
      expect(
        events.map((event) => event['operation_id']).toSet(),
        hasLength(1),
      );
      expect(events.map((event) => event['run_id']).toSet(), hasLength(1));
      expect(events.every((event) => event['process_role'] == 'nse'), isTrue);
      for (final checkpoint in [
        'badge_unread',
        'badge_missed',
        'badge_snapshot',
      ]) {
        expect(
          events
              .where((event) => event['checkpoint'] == checkpoint)
              .map((event) => event['result']),
          ['start', 'success'],
        );
      }
      final native = DiagnosticLogger(
        console: (_) {},
        file: (_) {},
        enabled: (_) => true,
      );
      for (final code in [
        'NSE_BADGE_SNAPSHOT',
        'NSE_BADGE_APPLIED',
        'NSE_NOTIFICATION_HINT',
      ]) {
        expect(
          native.nativeEvent(native.context(), {
            'event_code': code,
            'stage': 'notification',
            'result': 'success',
            'reason_code': 'none',
          }),
          isTrue,
        );
      }
      final unavailable = DiagnosticLogger(
        console: (_) => throw StateError('PRIVATE_CANARY'),
        file: (_) => throw StateError('PRIVATE_CANARY'),
        enabled: (_) => true,
      );
      expect(
        (await DurableBadgeComposition.read(
          storage: storage,
          diagnostic: unavailable.context(),
          check: () {},
        )).total,
        0,
      );
    },
  );

  test(
    'Runner snapshot failure retains last badge, then retry clears zero',
    () async {
      var fail = false;
      var counts = const DurableBadgeSnapshot(5, 2);
      final badge = _BadgeService(storage: storage);
      final coordinator = AppBadgeCoordinator(
        appBadgeService: badge,
        callsController: CallsController(
          repository: CallLogRepository(storage: storage),
        ),
        loadDurableUnreadMessagesCount: () =>
            throw StateError('Separate loader used'),
        loadDurableSnapshot: () async {
          if (fail) throw StateError('Protected state unavailable');
          return counts;
        },
      );
      await coordinator.refreshDurableCounts();
      expect(badge.total, 7);
      fail = true;
      await expectLater(coordinator.refreshDurableCounts(), throwsStateError);
      expect(badge.total, 7);
      expect(badge.writes, 1);
      fail = false;
      counts = const DurableBadgeSnapshot(0, 0);
      await coordinator.refreshDurableCounts();
      expect(badge.total, 0);
      expect(badge.writes, 2);
      await coordinator.dispose();
    },
  );

  test(
    'wake during in-flight Runner read reruns instead of dropping new count',
    () async {
      final pending = Completer<int>();
      var loads = 0;
      final badge = _BadgeService(storage: storage);
      final coordinator = AppBadgeCoordinator(
        appBadgeService: badge,
        callsController: CallsController(
          repository: CallLogRepository(storage: storage),
        ),
        loadDurableUnreadMessagesCount: () async =>
            ++loads == 1 ? pending.future : 7,
      );
      final first = coordinator.refreshDurableCounts();
      final next = coordinator.refreshDurableCounts();
      pending.complete(3);
      await Future.wait([first, next]);
      expect(loads, 2);
      expect(badge.total, 7);
      expect(badge.writes, 1);
      await coordinator.dispose();
    },
  );

  test(
    'direct/group overlap, duplicate replay, stale summary and restart',
    () async {
      final foreground = ChatDatabaseService.instance;
      for (final peer in ['direct', 'group:one']) {
        await summaries.save(peer, {'name': peer});
      }
      await Future.wait([
        _runBurst(
          '${root.path}/database',
          ChatDatabaseService.instance.encryptionKey!,
        ),
        foreground.upsertMessages(
          List.generate(40, (i) => _message('group:one', 'g$i')),
        ),
      ]);
      expect(await summaries.unreadMessagesCount(), 80);
      await Future.wait([
        _runBurst(
          '${root.path}/database',
          ChatDatabaseService.instance.encryptionKey!,
        ),
        summaries.save('direct', {'unreadCount': 1}),
      ]);
      expect(await summaries.unreadMessagesCount(), 80);
      await foreground.upsertMessages(
        List.generate(40, (i) => _message('direct', 'd$i', read: true)),
      );
      await headless.upsertMessages(
        List.generate(40, (i) => _message('direct', 'd$i')),
      );
      expect(await summaries.unreadMessagesCount(), 40);
      expect(
        (await foreground.getMessagesAsJson(
          'direct',
        )).every((m) => m['isRead'] == true),
        isTrue,
      );
      await foreground.deleteMessagesByIds('group:one', ['g0']);
      expect(await summaries.unreadMessagesCount(), 39);
      await headless.upsertChatSummary('direct', {'unreadCount': 999});
      expect((await summaries.get('direct'))!['unreadCount'], 0);
      await StorageService.resetForTesting();
      storage = StorageService(rootDirectoryResolver: () async => root);
      await storage.init();
      expect(await summaries.unreadMessagesCount(), 39);
    },
  );

  test('mark read covers durable history outside the loaded window', () async {
    final chat = Chat(peerId: 'direct', name: 'Peer');
    await summaries.save(chat.peerId, chat.toJson());
    await headless.upsertMessages(
      List.generate(100, (i) => _message(chat.peerId, '$i')),
    );
    chat.messagesLoaded = true;
    chat.hasMoreMessages = true;
    chat.messages = [Message.fromJson(_message(chat.peerId, '99'))];
    final repository = ChatRepository(
      storage: storage,
      ensureChat: (peer, {fallbackName}) => chat,
      persistChatSummary: (chat) => summaries.save(chat.peerId, chat.toJson()),
      isInitialUnreadAnchor: (m) => m.incoming && !m.isRead,
    );
    final marked = await const ChatReadStateService().markChatAsRead(
      chat.peerId,
      chats: {chat.peerId: chat},
      chatRepository: repository,
      persistLoadedChat: (_) => repository.persistLoadedChat(chat),
      persistChatSummary: (chat) => summaries.save(chat.peerId, chat.toJson()),
      notifyMessageUpdated: (_) {},
    );
    expect(marked, hasLength(100));
    expect(chat.messages.single.isRead, isTrue);
    expect(await summaries.unreadMessagesCount(), 0);
    // A background message appended after the visible window must survive save.
    await headless.upsertMessage(_message(chat.peerId, 'new'));
    chat.hasMoreMessages = false;
    await repository.persistLoadedChat(chat);
    expect(await ChatDatabaseService.instance.countMessages(chat.peerId), 101);
    expect(await summaries.unreadMessagesCount(), 1);
  });

  test('call history mutations and seen IDs survive overlap/restart', () async {
    final otherStorage = StorageService(
      rootDirectoryResolver: () async => root,
    );
    await otherStorage.initLightweight();
    final foreground = CallLogRepository(storage: storage);
    final background = CallLogRepository(storage: otherStorage);
    await Future.wait([
      foreground.prepend(_call('a')),
      background.prepend(_call('b')),
    ]);
    await background.prepend(_call('a'));
    expect(await foreground.loadMissedCallsBadgeCount(), 2);
    await foreground.markMissedCallsSeen();
    expect(await background.loadMissedCallsBadgeCount(), 0);
    await background.prepend(_call('late')); // endedAt precedes the seen action
    expect(await foreground.loadMissedCallsBadgeCount(), 1);
    await Future.wait([
      foreground.deleteById('a'),
      background.prepend(_call('new')),
    ]);
    expect((await foreground.readAll()).map((e) => e.id).toSet(), {
      'b',
      'late',
      'new',
    });
    await foreground.markMissedCallsSeen();
    await StorageService.resetForTesting();
    storage = StorageService(rootDirectoryResolver: () async => root);
    await storage.init();
    expect(
      await CallLogRepository(storage: storage).loadMissedCallsBadgeCount(),
      0,
    );
  });

  test(
    'schema v3 upgrade repairs counters and installs atomic triggers',
    () async {
      await headless.upsertMessage(_message('direct', 'one'));
      await headless.upsertChatSummary('direct', {'name': 'Peer'});
      for (final operation in ['insert', 'update', 'delete']) {
        await headless.customStatement('DROP TRIGGER chat_unread_$operation');
      }
      await headless.customStatement(
        'UPDATE chat_summaries SET unread_count = 999',
      );
      await headless.customStatement('PRAGMA user_version = 3');
      await StorageService.resetForTesting();
      storage = StorageService(rootDirectoryResolver: () async => root);
      await storage.init();
      expect(await summaries.unreadMessagesCount(), 1);
      await ChatDatabaseService.instance.upsertMessage(
        _message('direct', 'two'),
      );
      expect(await summaries.unreadMessagesCount(), 2);
      await ChatDatabaseService.instance.upsertMessage(
        _message('direct', 'one', read: true),
      );
      expect(await summaries.unreadMessagesCount(), 1);
    },
  );

  test(
    'single-flight snapshots and dispose do not publish after cleanup',
    () async {
      final pending = Completer<int>();
      var loads = 0;
      final coordinator = AppBadgeCoordinator(
        appBadgeService: _BadgeService(storage: storage),
        callsController: CallsController(
          repository: CallLogRepository(storage: storage),
        ),
        loadDurableUnreadMessagesCount: () {
          loads++;
          return pending.future;
        },
      );
      final first = coordinator.refreshDurableCounts();
      expect(identical(first, coordinator.refreshDurableCounts()), isTrue);
      final disposed = coordinator.dispose();
      pending.complete(4);
      await first;
      await disposed;
      expect(loads, 1);
      await coordinator.refreshDurableCounts();
      expect(loads, 1);
    },
  );

  test(
    'foreground polling restores cold counts and pauses in background',
    () async {
      await headless.upsertMessage(_message('direct', 'one'));
      await headless.upsertChatSummary('direct', {'name': 'Peer'});
      var loads = 0;
      final coordinator = AppBadgeCoordinator(
        appBadgeService: _BadgeService(storage: storage),
        callsController: CallsController(
          repository: CallLogRepository(storage: storage),
        ),
        loadDurableUnreadMessagesCount: () {
          loads++;
          return summaries.unreadMessagesCount();
        },
      );
      try {
        coordinator.setForeground(true);
        await coordinator.refreshDurableCounts();
        expect(coordinator.unreadMessagesCountListenable.value, 1);
        await headless.upsertMessage(_message('direct', 'two'));
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        await coordinator.refreshDurableCounts();
        expect(coordinator.unreadMessagesCountListenable.value, 2);
        coordinator.setForeground(false);
        final pausedLoads = loads;
        await headless.upsertMessage(_message('direct', 'three'));
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        expect(loads, pausedLoads);
        coordinator.setForeground(true);
        await coordinator.refreshDurableCounts();
        expect(coordinator.unreadMessagesCountListenable.value, 3);
      } finally {
        await coordinator.dispose();
      }
    },
  );

  testWidgets(
    'headless persistence updates both badges without shell rebuild',
    (tester) async {
      final service = _BadgeService(storage: storage);
      final calls = CallLogRepository(storage: storage);
      final coordinator = AppBadgeCoordinator(
        appBadgeService: service,
        callsController: CallsController(repository: calls),
        loadDurableUnreadMessagesCount: summaries.unreadMessagesCount,
      );
      var shellBuilds = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              shellBuilds++;
              return Scaffold(
                bottomNavigationBar: NavigationBar(
                  destinations: [
                    UnreadMessagesNavigationDestination(
                      unreadMessagesCount:
                          coordinator.unreadMessagesCountListenable,
                      label: 'Chats',
                    ),
                    UnreadMessagesNavigationDestination(
                      unreadMessagesCount:
                          coordinator.missedCallsCountListenable,
                      icon: Icons.call,
                      label: 'Calls',
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      await tester.runAsync(() async {
        await headless.upsertMessage(_message('direct', 'one'));
        await headless.upsertChatSummary('direct', {'name': 'Peer'});
        await calls.prepend(_call('call'));
        await coordinator.refreshDurableCounts();
      });
      await tester.pump();
      expect(find.byType(Badge), findsNWidgets(2));
      expect(shellBuilds, 1);
      expect(service.total, 2);
      await tester.runAsync(() async {
        await headless.upsertMessage(_message('direct', 'one', read: true));
        await calls.markMissedCallsSeen();
        await coordinator.refreshDurableCounts();
        await coordinator.refreshDurableCounts();
      });
      await tester.pump();
      expect(find.byType(Badge), findsNothing);
      expect(shellBuilds, 1);
      expect(service.total, 0);
      expect(service.writes, 2);
      await tester.pumpWidget(const SizedBox());
      await coordinator.dispose();
    },
  );
}
