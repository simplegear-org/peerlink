// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:drift/isolate.dart';
import 'package:sqlite3/sqlite3.dart' show Database, OpenMode, sqlite3;
import 'package:peerlink/core/platform/ios_storage_execution_guard.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/media_path_codec.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
part 'chat_database.g.dart';

class ChatSummaries extends Table {
  TextColumn get peerId => text()();
  TextColumn get name => text()();
  IntColumn get unreadCount => integer().withDefault(const Constant(0))();
  BoolColumn get messagesLoaded =>
      boolean().withDefault(const Constant(false))();
  BoolColumn get hasMoreMessages =>
      boolean().withDefault(const Constant(true))();
  TextColumn get lastMessageJson => text().nullable()();
  IntColumn get updatedAtMs => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {peerId};
}

class ChatMessages extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get messageId => text()();
  TextColumn get peerId => text()();
  IntColumn get timestampMs => integer()();
  TextColumn get payloadJson => text()();

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {peerId, messageId},
  ];
}

LazyDatabase _openChatDatabase(
  String directory,
  String? encryptionKey, {
  bool existingOnly = false,
}) {
  return LazyDatabase(() async {
    final dbFile = File(
      '$directory/${encryptionKey == null ? 'peerlink_chat.sqlite' : 'peerlink.sqlite'}',
    );
    if (existingOnly) {
      if (await FileSystemEntity.type(dbFile.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw StateError('Existing chat database unavailable');
      }
    } else {
      await dbFile.parent.create(recursive: true);
    }
    void setup(Database database) {
      // Configure contention handling before the keyed schema read.
      database.execute('PRAGMA busy_timeout = 5000');
      if (encryptionKey != null) {
        CanonicalDatabase.configure(database, encryptionKey);
      }
      // Foreground and Android headless isolates use separate SQLite
      // connections to this file. WAL permits readers during a writer and
      // busy_timeout serializes the single writer without SQLITE_BUSY.
      database.execute('PRAGMA journal_mode = WAL');
      database.execute('PRAGMA busy_timeout = 5000');
      database.execute('PRAGMA synchronous = NORMAL');
    }

    if (existingOnly) {
      // Native open must not recreate a missing canonical database.
      QueryExecutor openExisting() {
        final db = sqlite3.open(dbFile.path, mode: OpenMode.readWrite);
        try {
          setup(db);
          if (db.select('PRAGMA user_version').single.values.first != 4) {
            throw StateError('Existing chat schema is unavailable');
          }
          return NativeDatabase.opened(db, enableMigrations: false);
        } catch (_) {
          db.close();
          rethrow;
        }
      }

      if (encryptionKey == null) return openExisting();
      // Lazy open reports native failures over the Drift connection instead
      // of throwing during worker bootstrap.
      final worker = await DriftIsolate.spawn(
        () => LazyDatabase(() async => openExisting()),
      );
      try {
        return await worker.connect(singleClientMode: true);
      } catch (_) {
        await worker.shutdownAll();
        rethrow;
      }
    }

    // Plaintext connections exist only for legacy/test fixtures. Production
    // crypto/query work runs off the UI isolate.
    return encryptionKey == null
        ? NativeDatabase(dbFile, setup: setup)
        : NativeDatabase.createInBackground(dbFile, setup: setup);
  });
}

@DriftDatabase(tables: [ChatSummaries, ChatMessages])
class ChatDatabase extends _$ChatDatabase {
  ChatDatabase({
    required String directory,
    required String encryptionKey,
    bool existingOnly = false,
  }) : encryptionKey = encryptionKey,
       _mediaPaths = MediaPathCodec(
         '${Directory(directory).parent.path}/media',
       ),
       super(
         _openChatDatabase(
           directory,
           encryptionKey,
           existingOnly: existingOnly,
         ),
       );

  /// Plaintext legacy fixtures only; production always requires a secure key.
  ChatDatabase.plaintextForTesting({
    required String directory,
    bool existingOnly = false,
  }) : encryptionKey = null,
       _mediaPaths = MediaPathCodec(
         '${Directory(directory).parent.path}/media',
       ),
       super(_openChatDatabase(directory, null, existingOnly: existingOnly));

  final String? encryptionKey;

  final MediaPathCodec _mediaPaths;

  @override
  int get schemaVersion => 4;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createDeliveredEnvelopesTable();
      await _createUnreadTriggers();
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await customStatement('''
          CREATE TABLE chat_messages_v2 (
            id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
            message_id TEXT NOT NULL,
            peer_id TEXT NOT NULL,
            timestamp_ms INTEGER NOT NULL,
            payload_json TEXT NOT NULL,
            UNIQUE(peer_id, message_id)
          )
        ''');
        await customStatement('''
          INSERT OR REPLACE INTO chat_messages_v2
            (id, message_id, peer_id, timestamp_ms, payload_json)
          SELECT id, message_id, peer_id, timestamp_ms, payload_json
          FROM chat_messages
          ORDER BY id
        ''');
        await customStatement('DROP TABLE chat_messages');
        await customStatement(
          'ALTER TABLE chat_messages_v2 RENAME TO chat_messages',
        );
      }
      if (from < 3) {
        await _createDeliveredEnvelopesTable();
      }
      if (from < 4) {
        await _createUnreadTriggers();
      }
    },
  );

  Future<void> upsertChatSummary(
    String peerId,
    Map<String, dynamic> json,
  ) async {
    final rawLast = json['lastMessage'];
    String? lastMessageJson;
    int? updatedAtMs;
    if (rawLast is Map<String, dynamic>) {
      lastMessageJson = jsonEncode(_mediaPaths.message(rawLast, persist: true));
      final rawTimestamp = rawLast['timestamp'] as String?;
      updatedAtMs = DateTime.tryParse(
        rawTimestamp ?? '',
      )?.millisecondsSinceEpoch;
    }

    await transaction(() async {
      await into(chatSummaries).insertOnConflictUpdate(
        ChatSummariesCompanion(
          peerId: Value(peerId),
          name: Value((json['name'] as String?) ?? peerId),
          unreadCount: Value((json['unreadCount'] as int?) ?? 0),
          messagesLoaded: Value((json['messagesLoaded'] as bool?) ?? false),
          hasMoreMessages: Value((json['hasMoreMessages'] as bool?) ?? true),
          lastMessageJson: Value(lastMessageJson),
          updatedAtMs: Value(updatedAtMs),
        ),
      );
      // A stale UI/headless summary must never overwrite the durable count.
      await customStatement(
        '''
        UPDATE chat_summaries SET unread_count = (
          SELECT COUNT(*) FROM chat_messages
          WHERE peer_id = ? AND json_extract(payload_json, '\$.incoming') = 1
            AND COALESCE(json_extract(payload_json, '\$.isRead'), 1) = 0
        ) WHERE peer_id = ?
      ''',
        [peerId, peerId],
      );
    });
  }

  Future<int> unreadMessagesCount() async {
    final row = await customSelect(
      'SELECT COALESCE(SUM(unread_count), 0) AS total FROM chat_summaries',
      readsFrom: {chatSummaries},
    ).getSingle();
    return row.read<int>('total');
  }

  /// Same durable trigger-maintained count on an admitted query-only snapshot.
  static int unreadMessagesCountInSnapshot(Database db) =>
      db
              .select(
                'SELECT COALESCE(SUM(unread_count), 0) AS total FROM chat_summaries',
              )
              .single['total']
          as int;

  Future<void> _createUnreadTriggers() async {
    // Counters move in the same SQLite transaction as the message mutation.
    String unread(String row) =>
        "(COALESCE(json_extract($row.payload_json, '\$.incoming'), 0) = 1 AND "
        "COALESCE(json_extract($row.payload_json, '\$.isRead'), 1) = 0)";
    for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
      final delta = switch (operation) {
        'INSERT' => unread('NEW'),
        'DELETE' => '-${unread('OLD')}',
        _ => '${unread('NEW')} - ${unread('OLD')}',
      };
      final peer = operation == 'DELETE' ? 'OLD.peer_id' : 'NEW.peer_id';
      await customStatement('''
        CREATE TRIGGER IF NOT EXISTS chat_unread_${operation.toLowerCase()}
        AFTER $operation ON chat_messages BEGIN
          UPDATE chat_summaries
          SET unread_count = MAX(0, unread_count + ($delta))
          WHERE peer_id = $peer;
        END
      ''');
    }
    await customStatement('''
      UPDATE chat_summaries SET unread_count = (
        SELECT COUNT(*) FROM chat_messages m
        WHERE m.peer_id = chat_summaries.peer_id
          AND json_extract(m.payload_json, '\$.incoming') = 1
          AND COALESCE(json_extract(m.payload_json, '\$.isRead'), 1) = 0
      )
    ''');
  }

  Future<List<Map<String, dynamic>>> getAllChatSummariesAsJson() async {
    final rows =
        await (select(chatSummaries)..orderBy([
              (t) => OrderingTerm(
                expression: t.updatedAtMs,
                mode: OrderingMode.desc,
                nulls: NullsOrder.last,
              ),
              (t) => OrderingTerm(expression: t.peerId),
            ]))
            .get();

    return rows.map(_summaryRowToJson).toList(growable: false);
  }

  Future<Map<String, dynamic>?> getChatSummaryAsJson(String peerId) async {
    final row = await (select(
      chatSummaries,
    )..where((t) => t.peerId.equals(peerId))).getSingleOrNull();
    return row == null ? null : _summaryRowToJson(row);
  }

  /// Deletes only an empty summary; messages, media and recovery evidence are
  /// never deleted. Checks and removal share the SQLite writer transaction.
  Future<bool> deleteEmptySelfDirectSummary(String localPeerId) async {
    final peerId = localPeerId.trim();
    if (peerId.isEmpty || peerId.startsWith('group:')) return false;
    return transaction(() async {
      final row = await (select(
        chatSummaries,
      )..where((t) => t.peerId.equals(peerId))).getSingleOrNull();
      if (row == null ||
          row.lastMessageJson != null ||
          row.unreadCount != 0 ||
          await countMessages(peerId) != 0) {
        return false;
      }
      final tables = (await customSelect(
        "SELECT name FROM sqlite_master WHERE type='table'",
      ).get()).map((row) => row.read<String>('name')).toSet();
      for (final entry in {
        'media_references': 'owner',
        'message_attachments': 'peer_id',
        'media_versions': 'owner',
      }.entries) {
        if (!tables.contains(entry.key)) continue;
        final refs = await customSelect(
          'SELECT 1 FROM ${entry.key} WHERE ${entry.value} = ? LIMIT 1',
          variables: [Variable(peerId)],
        ).get();
        if (refs.isNotEmpty) return false;
      }
      if (tables.contains('application_state_nodes')) {
        // Existing outbound queues and group metadata may retain ownership even
        // when no message row exists. Local identity/profile state is unrelated.
        final refs = await customSelect(
          """
          SELECT 1 FROM application_state_nodes
          WHERE ((instr(path, 'outgoing_relay_media_state') > 0
            OR instr(path, 'reliable') > 0)
            AND (instr(path, ?) > 0 OR instr(COALESCE(value_json, ''), ?) > 0))
          OR ((box = 'peerlink.group_meta' OR instr(path, 'peerlink.group_meta.v1') > 0)
            AND instr(path, ?) > 0)
          LIMIT 1
        """,
          variables: [Variable(peerId), Variable(peerId), Variable(peerId)],
        ).get();
        if (refs.isNotEmpty) return false;
      }
      await deleteChatSummary(peerId);
      return true;
    });
  }

  Future<void> deleteChatSummary(String peerId) {
    return (delete(chatSummaries)..where((t) => t.peerId.equals(peerId))).go();
  }

  Future<void> upsertMessage(Map<String, dynamic> json) async {
    final timestamp = DateTime.tryParse(json['timestamp'] as String? ?? '');
    final messageId = json['id'] as String;
    final peerId = json['peerId'] as String;
    final timestampMs = timestamp?.millisecondsSinceEpoch ?? 0;
    final payloadJson = jsonEncode(_mediaPaths.message(json, persist: true));

    await customStatement(
      '''
      INSERT INTO chat_messages (message_id, peer_id, timestamp_ms, payload_json)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(peer_id, message_id) DO UPDATE SET
        timestamp_ms = excluded.timestamp_ms,
        payload_json = CASE
          WHEN json_extract(chat_messages.payload_json, '\$.isRead') = 1
          THEN json_set(excluded.payload_json, '\$.isRead', json('true'))
          ELSE excluded.payload_json END
      ''',
      <Object>[messageId, peerId, timestampMs, payloadJson],
    );
  }

  Future<void> upsertMessages(List<Map<String, dynamic>> messages) async {
    if (messages.isEmpty) {
      return;
    }
    await transaction(() async {
      for (final message in messages) {
        await upsertMessage(message);
      }
    });
  }

  Future<void> replaceMessages(
    String peerId,
    List<Map<String, dynamic>> messages,
  ) async {
    await transaction(() async {
      await (delete(chatMessages)..where((t) => t.peerId.equals(peerId))).go();
      if (messages.isEmpty) {
        return;
      }
      for (final message in messages) {
        await upsertMessage(message);
      }
    });
  }

  Future<List<Map<String, dynamic>>> getMessagesAsJson(String peerId) async {
    final query = select(chatMessages)
      ..where((t) => t.peerId.equals(peerId))
      ..orderBy([
        (t) => OrderingTerm(expression: t.timestampMs),
        (t) => OrderingTerm(expression: t.id),
      ]);
    final rows = await query.get();
    return Future.wait(rows.map(_messageRowToJson));
  }

  /// Cap persisted text before it crosses the SQL worker boundary. No history
  /// scan or lazy path migration is needed for this existing-only projection.
  Future<Map<String, dynamic>?> getBoundedMessage(
    String peerId,
    String? messageId,
    int maxBytes,
  ) async {
    final row = await customSelect(
      '''SELECT CASE WHEN length(CAST(payload_json AS BLOB)) <= ?
        THEN payload_json END AS payload FROM chat_messages
        WHERE peer_id = ? ${messageId == null ? '' : 'AND message_id = ?'}
        ORDER BY timestamp_ms DESC, id DESC LIMIT 1''',
      variables: [
        Variable(maxBytes),
        Variable(peerId),
        if (messageId != null) Variable(messageId),
      ],
      readsFrom: {chatMessages},
    ).getSingleOrNull();
    if (row == null) return null;
    final raw = row.readNullable<String>('payload');
    if (raw == null) throw StateError('Message exceeds bounded admission');
    return _mediaPaths.message(
      jsonDecode(raw) as Map<String, dynamic>,
      persist: false,
    );
  }

  Future<Map<String, dynamic>?> getBoundedChatSummary(
    String peerId,
    int maxBytes,
  ) async {
    // Omit embedded historical payloads entirely from the local-state view.
    final row = await customSelect(
      '''SELECT CASE WHEN length(CAST(name AS BLOB)) <= ? THEN name END AS name,
        unread_count
        FROM chat_summaries WHERE peer_id = ?''',
      variables: [Variable(maxBytes), Variable(peerId)],
      readsFrom: {chatSummaries},
    ).getSingleOrNull();
    if (row == null) return null;
    final name = row.readNullable<String>('name');
    if (name == null) {
      throw StateError('Summary exceeds bounded admission');
    }
    return {
      'peerId': peerId,
      'name': name,
      'unreadCount': row.read<int>('unread_count'),
      'messagesLoaded': false,
      'hasMoreMessages': true,
    };
  }

  Future<List<Map<String, dynamic>>> getLatestMessagesAsJson(
    String peerId,
    int limit,
  ) async {
    final query = select(chatMessages)
      ..where((t) => t.peerId.equals(peerId))
      ..orderBy([
        (t) => OrderingTerm(expression: t.timestampMs, mode: OrderingMode.desc),
        (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
      ])
      ..limit(limit);
    final rows = await query.get();
    final json = await Future.wait(rows.map(_messageRowToJson));
    return json.reversed.toList(growable: false);
  }

  Future<List<Map<String, dynamic>>> getMessagesPageAsJson(
    String peerId,
    int offset,
    int limit,
  ) async {
    final query = select(chatMessages)
      ..where((t) => t.peerId.equals(peerId))
      ..orderBy([
        (t) => OrderingTerm(expression: t.timestampMs, mode: OrderingMode.desc),
        (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
      ])
      ..limit(limit, offset: offset);
    final rows = await query.get();
    final json = await Future.wait(rows.map(_messageRowToJson));
    return json.reversed.toList(growable: false);
  }

  Future<int> countMessages(String peerId) async {
    final expr = chatMessages.id.count();
    final query = selectOnly(chatMessages)
      ..addColumns([expr])
      ..where(chatMessages.peerId.equals(peerId));
    final row = await query.getSingle();
    return row.read(expr) ?? 0;
  }

  Future<int?> getMessageOffsetFromNewest(
    String peerId,
    String messageId,
  ) async {
    final target =
        await (select(chatMessages)..where(
              (t) => t.peerId.equals(peerId) & t.messageId.equals(messageId),
            ))
            .getSingleOrNull();
    if (target == null) {
      return null;
    }

    final Expression<int> newerExpr = chatMessages.id.count();
    final newerQuery = selectOnly(chatMessages)
      ..addColumns([newerExpr])
      ..where(
        chatMessages.peerId.equals(peerId) &
            ((chatMessages.timestampMs.isBiggerThanValue(target.timestampMs)) |
                (chatMessages.timestampMs.equals(target.timestampMs) &
                    chatMessages.id.isBiggerThanValue(target.id))),
      );
    final newerRow = await newerQuery.getSingle();
    return newerRow.read<int>(newerExpr) ?? 0;
  }

  Future<void> deleteMessages(String peerId) {
    return (delete(chatMessages)..where((t) => t.peerId.equals(peerId))).go();
  }

  Future<void> deleteAllData() async {
    await batch((batch) {
      batch.deleteAll(chatMessages);
      batch.deleteAll(chatSummaries);
    });
  }

  Future<void> deleteMessagesByIds(
    String peerId,
    List<String> messageIds,
  ) async {
    if (messageIds.isEmpty) {
      return;
    }
    await (delete(
          chatMessages,
        )..where((t) => t.peerId.equals(peerId) & t.messageId.isIn(messageIds)))
        .go();
  }

  Future<List<Map<String, dynamic>>> getConversationHeadsAsJson() async {
    final rows = await customSelect(
      '''
      SELECT m.id, m.peer_id, m.payload_json
      FROM chat_messages m
      INNER JOIN (
        SELECT peer_id, MAX(timestamp_ms) AS max_timestamp
        FROM chat_messages
        GROUP BY peer_id
      ) latest
      ON latest.peer_id = m.peer_id AND latest.max_timestamp = m.timestamp_ms
      ORDER BY m.timestamp_ms DESC, m.id DESC
      ''',
      readsFrom: {chatMessages},
    ).get();

    final seenPeers = <String>{};
    final result = <Map<String, dynamic>>[];
    for (final row in rows) {
      final peerId = row.read<String>('peer_id');
      final payload = row.read<String>('payload_json');
      if (seenPeers.contains(peerId)) {
        continue;
      }
      seenPeers.add(peerId);
      result.add(await _decodeMessage(row.read<int>('id'), payload));
    }
    return result;
  }

  Future<void> clearAll() async {
    await batch((batch) {
      batch.deleteAll(chatMessages);
      batch.deleteAll(chatSummaries);
    });
  }

  /// Bounded existence-only classification; never load a different chat's text.
  Future<bool> messageIdBelongsToAnotherConversation(
    String messageId,
    String peerId,
  ) async {
    // Limit physical rows visited: message_id has no standalone index.
    // This diagnostic cannot authorize presentation and can report "unknown"
    // for old messages outside the most recent window.
    final row = await customSelect(
      '''SELECT 1 FROM (
        SELECT message_id, peer_id FROM chat_messages
        ORDER BY id DESC LIMIT 256
      ) WHERE message_id = ? AND peer_id != ? LIMIT 1''',
      variables: [Variable<String>(messageId), Variable<String>(peerId)],
      readsFrom: {chatMessages},
    ).getSingleOrNull();
    return row != null;
  }

  Future<bool> containsDeliveredEnvelope(String envelopeId) async {
    final row = await customSelect(
      'SELECT 1 FROM delivered_envelopes WHERE envelope_id = ? LIMIT 1',
      variables: [Variable<String>(envelopeId)],
    ).getSingleOrNull();
    return row != null;
  }

  Future<void> markDeliveredEnvelope(String envelopeId) async {
    await markDeliveredEnvelopes(<String>[envelopeId]);
  }

  /// Transactional first-writer claim for request-local notification projection.
  /// Reuses the delivered ledger/schema and retention policy.
  Future<bool> markDeliveredEnvelopeIfAbsent(
    String envelopeId,
  ) => transaction(() async {
    final changed = await customUpdate(
      'INSERT OR IGNORE INTO delivered_envelopes(envelope_id, delivered_at_ms) VALUES (?, ?)',
      variables: [
        Variable<String>(envelopeId),
        Variable<int>(DateTime.now().millisecondsSinceEpoch),
      ],
    );
    await markDeliveredEnvelopes([envelopeId]);
    return changed == 1;
  });

  Future<void> markDeliveredEnvelopes(Iterable<String> envelopeIds) async {
    final ids = envelopeIds.toSet().toList(growable: false);
    if (ids.isEmpty) {
      return;
    }
    await transaction(() async {
      final deliveredAtMs = DateTime.now().millisecondsSinceEpoch;
      for (final envelopeId in ids) {
        await customStatement(
          'INSERT OR IGNORE INTO delivered_envelopes(envelope_id, delivered_at_ms) VALUES (?, ?)',
          [envelopeId, deliveredAtMs],
        );
      }
      await customStatement('''
        DELETE FROM delivered_envelopes
        WHERE envelope_id IN (
          SELECT envelope_id FROM delivered_envelopes
          ORDER BY delivered_at_ms DESC
          LIMIT -1 OFFSET 5000
        )
      ''');
    });
  }

  Future<void> _createDeliveredEnvelopesTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS delivered_envelopes (
        envelope_id TEXT NOT NULL PRIMARY KEY,
        delivered_at_ms INTEGER NOT NULL
      )
    ''');
    await customStatement('''
      CREATE INDEX IF NOT EXISTS delivered_envelopes_delivered_at
      ON delivered_envelopes(delivered_at_ms)
    ''');
  }

  Map<String, dynamic> _summaryRowToJson(ChatSummary row) {
    return <String, dynamic>{
      'peerId': row.peerId,
      'name': row.name,
      'unreadCount': row.unreadCount,
      'messagesLoaded': row.messagesLoaded,
      'hasMoreMessages': row.hasMoreMessages,
      'lastMessage': row.lastMessageJson == null
          ? null
          : _mediaPaths.message(
              jsonDecode(row.lastMessageJson!) as Map<String, dynamic>,
              persist: false,
            ),
    };
  }

  Future<Map<String, dynamic>> _messageRowToJson(ChatMessage row) =>
      _decodeMessage(row.id, row.payloadJson);

  Future<Map<String, dynamic>> _decodeMessage(int id, String payload) async {
    final json = jsonDecode(payload) as Map<String, dynamic>;
    final durable = jsonEncode(_mediaPaths.message(json, persist: true));
    if (durable != payload) {
      // Lazy/idempotent conversion of current-root legacy absolute paths.
      // Compare-and-set cannot overwrite a concurrent headless message update.
      await customStatement(
        'UPDATE chat_messages SET payload_json = ? WHERE id = ? AND payload_json = ?',
        [durable, id, payload],
      );
    }
    return _mediaPaths.message(json, persist: false);
  }
}

class ChatDatabaseService {
  static ChatDatabase? _database;
  static bool _initialized = false;
  static Future<void>? _initializationFuture;
  static Future<void>? _recoveryFuture;
  static Future<void>? _idleCloseFuture;
  static Future<void>? _ownerCloseFuture;
  static ({String directory, String? encryptionKey})? _configuration;
  static bool _closeWhenIdle = false;
  static bool _existingOnly = false;
  static bool _closeFailed = false;
  static int _activeOperations = 0;
  static Completer<void>? _drained;

  static int get activeOperationCount => _activeOperations;
  static bool get hasOpenConnection => _database != null;
  static bool get isInitialized =>
      _configuration != null &&
      !_closeFailed &&
      (_initialized || _existingOnly);

  static Future<void> initialize({
    required String directory,
    required String encryptionKey,
  }) => _initializeOwner(directory: directory, encryptionKey: encryptionKey);

  static Future<void> initializePlaintextForTesting({
    required String directory,
  }) => _initializeOwner(directory: directory);

  static Future<void> _initializeOwner({
    required String directory,
    String? encryptionKey,
  }) async {
    if (_ownerCloseFuture != null) {
      throw StateError('Chat database owner is closing');
    }
    await _initialize(directory: directory, encryptionKey: encryptionKey);
    await _closeIdleConnection();
  }

  static Future<void> _initialize({
    required String directory,
    String? encryptionKey,
  }) async {
    await _idleCloseFuture;
    if (_closeFailed) {
      throw StateError('Chat database close was not confirmed');
    }
    final config = _configuration;
    if (config != null &&
        (config.directory != directory ||
            config.encryptionKey != encryptionKey)) {
      throw StateError('Chat database owner is already configured');
    }
    if (_initialized) return;
    final currentInitialization = _initializationFuture;
    if (currentInitialization != null) {
      await currentInitialization;
      return;
    }
    _configuration = (directory: directory, encryptionKey: encryptionKey);
    _initializationFuture = () async {
      IosStorageExecutionGuard? guard;
      try {
        guard = await IosStorageExecutionGuard.acquire();
        guard.check();
        _database = encryptionKey == null
            ? ChatDatabase.plaintextForTesting(
                directory: directory,
                existingOnly: _existingOnly,
              )
            : ChatDatabase(
                directory: directory,
                encryptionKey: encryptionKey,
                existingOnly: _existingOnly,
              );
        await _database!.customSelect('SELECT 1').get();
        _initialized = true;
        _existingOnly = true;
      } catch (openError) {
        final failed = _database;
        try {
          await failed?.close();
          _database = null;
        } catch (closeError) {
          // Drift's lazy executor can rethrow the failed open when there was
          // no delegate to close. Preserve a fence for a distinct close error.
          if (identical(openError, closeError)) {
            _database = null;
          } else {
            _closeFailed = true;
          }
        }
        AppFileLogger.context.event(
          DiagnosticEventCode.storageChatQuiesce,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          DiagnosticResult.failed,
          reason: _closeFailed
              ? DiagnosticReason.databaseFailure
              : DiagnosticReason.databaseUnavailable,
        );
        rethrow;
      } finally {
        await guard?.release();
        _initializationFuture = null;
      }
    }();
    await _initializationFuture;
  }

  /// Runner may release its idle worker without releasing canonical ownership.
  /// A later admitted operation reopens only the existing file with the key.
  static Future<void> setCloseWhenIdle(bool enabled) {
    _closeWhenIdle = enabled;
    if (!enabled) return Future<void>.value();
    if (_activeOperations != 0) {
      AppFileLogger.context.event(
        DiagnosticEventCode.storageChatQuiesce,
        DiagnosticComponent.storage,
        DiagnosticStage.cleanup,
        DiagnosticResult.deferred,
        reason: DiagnosticReason.writerLeaseInFlight,
        count: _activeOperations,
      );
    }
    return _closeIdleConnection();
  }

  static Future<void> _closeIdleConnection({bool guardHeld = false}) {
    final pending = _idleCloseFuture;
    if (pending != null) return pending;
    if (!_closeWhenIdle ||
        _ownerCloseFuture != null ||
        _activeOperations != 0 ||
        _initializationFuture != null ||
        _recoveryFuture != null ||
        !_initialized ||
        _closeFailed) {
      return Future<void>.value();
    }
    final database = _database!;
    final diagnostic = AppFileLogger.newContext;
    diagnostic.event(
      DiagnosticEventCode.storageChatQuiesce,
      DiagnosticComponent.storage,
      DiagnosticStage.cleanup,
      DiagnosticResult.start,
    );
    final closing = () async {
      IosStorageExecutionGuard? guard;
      try {
        if (!guardHeld) {
          try {
            guard = await IosStorageExecutionGuard.acquire(cleanup: true);
          } on StorageExecutionDenied {
            // This is cleanup of an already open worker. Release its database
            // descriptors even when the OS has closed fresh admission.
          }
        }
        await database.close();
        _database = null;
        _initialized = false;
        diagnostic.event(
          DiagnosticEventCode.storageChatQuiesce,
          DiagnosticComponent.storage,
          DiagnosticStage.cleanup,
          DiagnosticResult.success,
          count: 0,
        );
      } catch (_) {
        _closeFailed = true;
        diagnostic.event(
          DiagnosticEventCode.storageChatQuiesce,
          DiagnosticComponent.storage,
          DiagnosticStage.cleanup,
          DiagnosticResult.failed,
          reason: DiagnosticReason.databaseFailure,
        );
        rethrow;
      } finally {
        await guard?.release();
      }
    }();
    return _idleCloseFuture = closing.whenComplete(() {
      _idleCloseFuture = null;
    });
  }

  static Future<void> resetForTesting() async {
    await close();
    _closeWhenIdle = false;
  }

  static Future<void> close({String? directory}) {
    if (directory != null && _configuration?.directory != directory) {
      return Future<void>.value();
    }
    final pending = _ownerCloseFuture;
    if (pending != null) return pending;
    final closing = () async {
      if (_activeOperations != 0) {
        await (_drained ??= Completer<void>()).future;
      }
      await _initializationFuture;
      await _recoveryFuture;
      await _idleCloseFuture;
      await _database?.close();
      _database = null;
      _initialized = false;
      _existingOnly = false;
      _closeFailed = false;
      _configuration = null;
    }();
    return _ownerCloseFuture = closing.whenComplete(() {
      _ownerCloseFuture = null;
    });
  }

  static ChatDatabase get instance {
    final database = _database;
    if (database == null || !_initialized || _closeFailed) {
      throw StateError('ChatDatabaseService not initialized');
    }
    return database;
  }

  static Future<T> runWithRecovery<T>(
    Future<T> Function(ChatDatabase database) action, {
    required String operation,
  }) async {
    if (_ownerCloseFuture != null || _closeFailed) {
      throw StateError('Chat database owner is unavailable');
    }
    _activeOperations++;
    IosStorageExecutionGuard? guard;
    try {
      guard = await IosStorageExecutionGuard.acquire();
      await _idleCloseFuture;
      await _initializationFuture;
      await _recoveryFuture;
      guard.check();
      if (!_initialized && _existingOnly) {
        final config = _configuration!;
        await _initialize(
          directory: config.directory,
          encryptionKey: config.encryptionKey,
        );
      }
      guard.check();
      try {
        return await action(instance);
      } catch (error) {
        // Never close a worker underneath another admitted operation.
        if (!_isRecoverableSqliteError(error) ||
            _activeOperations != 1 ||
            _ownerCloseFuture != null) {
          rethrow;
        }
        await _recover();
        guard.check();
        return await action(instance);
      }
    } finally {
      _activeOperations--;
      try {
        if (_activeOperations == 0) {
          _drained?.complete();
          _drained = null;
          try {
            await _closeIdleConnection(guardHeld: guard != null);
          } catch (_) {
            // The failure is logged and blocks admission; never retry a
            // successful durable operation because idle close failed.
          }
        }
      } finally {
        await guard?.release();
      }
    }
  }

  static bool _isRecoverableSqliteError(Object error) {
    final text = error.toString();
    return text.contains('SqliteException(14)') ||
        text.contains('unable to open database file');
  }

  static Future<void> _recover() async {
    final pending = _recoveryFuture;
    if (pending != null) {
      await pending;
      return;
    }
    final config = _configuration;
    if (config == null) throw StateError('Chat database owner unavailable');
    _recoveryFuture = () async {
      try {
        await _database?.close();
      } catch (_) {
        _closeFailed = true;
        rethrow;
      }
      _database = null;
      _initialized = false;
      await _initialize(
        directory: config.directory,
        encryptionKey: config.encryptionKey,
      );
    }();
    try {
      await _recoveryFuture;
    } finally {
      _recoveryFuture = null;
    }
  }
}
