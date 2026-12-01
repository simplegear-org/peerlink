import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late Directory legacy;
  late CanonicalApplicationState state;
  const key =
      '1111111111111111111111111111111111111111111111111111111111111111';
  String path() => '${root.path}/database/peerlink.sqlite';
  File source(String box) => File('${legacy.path}/peerlink.$box.json');
  Future<void> open({bool foreground = true}) => state.openCanonical(
    legacyDirectory: legacy,
    databasePath: path(),
    encryptionKey: key,
    foreground: foreground,
  );
  setUp(() async {
    state = CanonicalApplicationState();
    root = await Directory.systemTemp.createTemp('state-migration-');
    legacy = Directory('${root.path}/secure_storage');
    await ApplicationPersistence.initialize(directory: legacy);
    await Directory('${root.path}/database').create();
    final db = sqlite3.open(path());
    CanonicalDatabase.configure(db, key);
    db.execute('PRAGMA user_version = 0');
    db.close();
  });
  tearDown(() async {
    state.close();
    ApplicationPersistence.resetForTesting();
    await root.delete(recursive: true);
  });

  test(
    'all boxes preserve nested types and leave only encrypted state',
    () async {
      final box = {
        'peer/[]': {
          'name': 'private name',
          'null': null,
          'bool': true,
          'int': 12,
          'float': 1.25,
          'members': ['a', 'b'],
          'empty': <dynamic>[],
          'map': <String, dynamic>{},
        },
      };
      for (final name in [
        'contacts',
        'calls',
        'settings',
        'group_meta',
        'chats',
      ]) {
        await source(name).writeAsString(jsonEncode(box));
      }
      await source('storage_maintenance.version').writeAsString('1');
      await expectLater(open(foreground: false), throwsStateError);
      await open();
      for (final name in [
        'contacts',
        'calls',
        'settings',
        'group_meta',
        'chats',
      ]) {
        expect(jsonDecode((await state.readBox('peerlink.$name'))!), box);
        expect(await source(name).exists(), isFalse);
      }
      expect(await state.readBox('peerlink.storage_maintenance.version'), '1');
      state.close();
      ApplicationPersistence.resetForTesting();
      await ApplicationPersistence.initialize(directory: legacy);
      await open(foreground: false);
      expect(jsonDecode((await state.readBox('peerlink.contacts'))!), box);
      expect(
        String.fromCharCodes(await File(path()).readAsBytes()),
        isNot(contains('private name')),
      );
      final unkeyed = sqlite3.open(path());
      try {
        expect(
          () => unkeyed.select('SELECT * FROM application_state_nodes'),
          throwsA(isA<SqliteException>()),
        );
      } finally {
        unkeyed.close();
      }
    },
  );

  test('invalid source rolls back every box and preserves all sources', () async {
    await source('contacts').writeAsString('{"peer":{"name":"name"}}');
    await source('settings').writeAsString('{broken');
    await expectLater(open(), throwsStateError);
    expect(await source('contacts').exists(), isTrue);
    expect(await source('settings').readAsString(), '{broken');
    final db = sqlite3.open(path());
    try {
      CanonicalDatabase.configure(db, key);
      expect(
        db.select(
          "SELECT name FROM sqlite_master WHERE name='application_state_nodes'",
        ),
        isEmpty,
      );
    } finally {
      db.close();
    }
    await source('settings').writeAsString('{}');
    await open();
    expect(jsonDecode((await state.readBox('peerlink.contacts'))!), {
      'peer': {'name': 'name'},
    });
  });

  test(
    'restart cleans validated source and refuses conflicting cleanup',
    () async {
      const raw = '{"counter":1}';
      await source('settings').writeAsString(raw);
      await open();
      state.close();
      ApplicationPersistence.resetForTesting();
      await source('settings').writeAsString('{"counter":9}');
      await ApplicationPersistence.initialize(directory: legacy);
      await expectLater(open(foreground: false), throwsStateError);
      await expectLater(open(), throwsStateError);
      expect(await source('settings').exists(), isTrue);
      await source('settings').writeAsString(raw);
      await open();
      expect(await source('settings').exists(), isFalse);
      expect(jsonDecode((await state.readBox('peerlink.settings'))!), {
        'counter': 1,
      });
    },
  );

  test(
    'small update touches one row and failed mutation leaves durable state intact',
    () async {
      await open();
      await state.writeBox(
        'peerlink.calls',
        jsonEncode({
          'items': List.generate(50, (i) => {'id': i, 'read': false}),
        }),
      );
      final observer = sqlite3.open(path());
      try {
        CanonicalDatabase.configure(observer, key);
        observer.execute('CREATE TABLE mutations (path TEXT)');
        observer.execute(
          'CREATE TRIGGER count_state AFTER UPDATE ON application_state_nodes BEGIN INSERT INTO mutations VALUES (NEW.path); END',
        );
        await state.mutateBox('peerlink.calls', (box) {
          (box['items'] as List)[25]['read'] = true;
        });
        expect(observer.select('SELECT * FROM mutations'), hasLength(1));
        await expectLater(
          state.mutateBox('peerlink.calls', (box) {
            box.clear();
            throw StateError('failure');
          }),
          throwsStateError,
        );
        final box = jsonDecode((await state.readBox('peerlink.calls'))!);
        expect(box['items'], hasLength(50));
        expect(box['items'][25]['read'], isTrue);
        await expectLater(
          state.writeBox('peerlink.identity', '{}'),
          throwsArgumentError,
        );
      } finally {
        observer.close();
      }
    },
  );
  test(
    'expiration inside SQLite mutation allows commit and fences the next writer',
    () async {
      await open();
      var now = DateTime.utc(2026, 11, 28);
      final execution = InboundExecution(
        deadline: now.add(const Duration(seconds: 1)),
        cancellation: InboundCancellation(),
        now: () => now,
        isNse: false,
      );
      await execution.run(() async {
        await state.mutateBox('peerlink.settings', (box) {
          box['durable'] = true;
          now = now.add(const Duration(seconds: 2));
        });
        await expectLater(
          state.mutateBox('peerlink.settings', (box) => box['late'] = true),
          throwsA(isA<InboundStopped>()),
        );
      });
      expect(jsonDecode((await state.readBox('peerlink.settings'))!), {
        'durable': true,
      });
      expect(ApplicationPersistence.activeWriterLeaseCount, 0);
      expect(CanonicalApplicationState.activeConnectionCount, 0);
    },
  );

  test(
    'canonical writer contention yields and invokes mutation once',
    () async {
      await open();
      final writer = sqlite3.open(path());
      CanonicalDatabase.configure(writer, key);
      writer.execute('BEGIN IMMEDIATE');
      var calls = 0;
      var ticks = 0;
      var released = false;
      final heartbeat = Timer.periodic(
        const Duration(milliseconds: 10),
        (_) => ticks++,
      );
      final release = Timer(const Duration(milliseconds: 150), () {
        writer.execute('COMMIT');
        released = true;
      });
      try {
        await state.mutateBox('peerlink.settings', (box) {
          calls++;
          box['counter'] = 1;
        });
        expect(released, isTrue);
        expect(ticks, greaterThan(3));
        expect(calls, 1);
        expect(jsonDecode((await state.readBox('peerlink.settings'))!), {
          'counter': 1,
        });
      } finally {
        heartbeat.cancel();
        release.cancel();
        if (!released) writer.execute('ROLLBACK');
        writer.close();
      }
    },
  );

  test(
    'active writer lease is observed only while the transaction is held',
    () async {
      final entered = Completer<void>();
      final resume = Completer<void>();
      final write = ApplicationPersistence.withMutationLock('audit', () async {
        entered.complete();
        await resume.future;
      });
      await entered.future;
      expect(ApplicationPersistence.activeWriterLeaseCount, 1);
      expect(ApplicationPersistence.oldestWriterLeaseAge, isNot(Duration.zero));
      resume.complete();
      await write;
      expect(ApplicationPersistence.activeWriterLeaseCount, 0);
      expect(ApplicationPersistence.oldestWriterLeaseAge, Duration.zero);
      await expectLater(
        ApplicationPersistence.withMutationLock('audit', () async {
          throw StateError('synthetic rollback');
        }),
        throwsStateError,
      );
      expect(ApplicationPersistence.activeWriterLeaseCount, 0);
    },
  );

  test('database failure rolls back partially applied nodes', () async {
    await open();
    await state.writeBox('peerlink.settings', '{"a":1,"b":1}');
    final observer = sqlite3.open(path());
    try {
      CanonicalDatabase.configure(observer, key);
      observer.execute(
        "CREATE TRIGGER reject_state BEFORE UPDATE ON application_state_nodes "
        "WHEN NEW.path = '[\"b\"]' BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
      );
      await expectLater(
        state.mutateBox('peerlink.settings', (box) {
          box['a'] = 2;
          box['b'] = 2;
        }),
        throwsA(isA<SqliteException>()),
      );
      expect(jsonDecode((await state.readBox('peerlink.settings'))!), {
        'a': 1,
        'b': 1,
      });
      observer.execute('DROP TRIGGER reject_state');
      await state.mutateBox('peerlink.settings', (box) {
        box['a'] = 3;
      });
      expect(jsonDecode((await state.readBox('peerlink.settings'))!), {
        'a': 3,
        'b': 1,
      });
    } finally {
      observer.close();
    }
  });
  test('missing live canonical database never creates a replacement', () async {
    await open();
    await File(path()).delete();
    await expectLater(
      state.readBox('peerlink.settings'),
      throwsA(isA<SqliteException>()),
    );
    expect(await File(path()).exists(), isFalse);
  });
}
