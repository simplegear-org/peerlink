// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'package:sqlite3/sqlite3.dart';
import 'dart:convert';
import '../../../core/runtime/structured_diagnostic.dart';

class _ChatArchiveRecoveryFailure extends StateError
    implements DiagnosticFailure {
  _ChatArchiveRecoveryFailure(this.diagnosticReason)
    : super('Chat archive recovery unavailable');
  @override
  final DiagnosticReason diagnosticReason;
}

/// Explicit archive recovery before repositories open. The caller owns the
/// encrypted destination connection, mutation lease and authenticated sources.
/// Existing messages and contact names remain authoritative. All new rows and
/// summary projections commit together; repeated recovery is idempotent.
int mergeChatRecoveryRows({
  required Database destination,
  required List<Map<String, Object?>> messages,
  required Map<String, Map<String, Object?>> summaries,
}) {
  destination.execute('BEGIN IMMEDIATE');
  var added = 0;
  try {
    for (final row in messages) {
      final peer = row['peer_id'] as String;
      final id = row['message_id'] as String;
      if (destination.select(
        'SELECT 1 FROM chat_messages WHERE peer_id=? AND message_id=?',
        [peer, id],
      ).isNotEmpty) {
        continue;
      }
      final payload = jsonDecode(row['payload_json'] as String) as Map;
      if (payload['id'] != id || payload['peerId'] != peer) {
        throw _ChatArchiveRecoveryFailure(DiagnosticReason.invalidEnvelope);
      }
      final summary = summaries[peer];
      if (summary == null) {
        throw _ChatArchiveRecoveryFailure(
          DiagnosticReason.recoveryEvidenceUnaccounted,
        );
      }
      destination.execute(
        '''
        INSERT INTO chat_summaries(peer_id,name,unread_count,messages_loaded,
          has_more_messages,last_message_json,updated_at_ms)
        VALUES(?,?,0,0,1,NULL,NULL) ON CONFLICT(peer_id) DO NOTHING
      ''',
        [peer, summary['name']],
      );
      destination.execute(
        '''
        INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json)
        VALUES(?,?,?,?)
      ''',
        [id, peer, row['timestamp_ms'], row['payload_json']],
      );
      added++;
    }
    destination.execute('''
      UPDATE chat_summaries SET unread_count=(SELECT count(*) FROM chat_messages m
        WHERE m.peer_id=chat_summaries.peer_id
        AND json_extract(m.payload_json,'\$.incoming')=1
        AND coalesce(json_extract(m.payload_json,'\$.isRead'),1)=0),
      last_message_json=(SELECT payload_json FROM chat_messages m
        WHERE m.peer_id=chat_summaries.peer_id ORDER BY timestamp_ms DESC,id DESC LIMIT 1),
      updated_at_ms=(SELECT max(timestamp_ms) FROM chat_messages m
        WHERE m.peer_id=chat_summaries.peer_id)
      WHERE EXISTS(SELECT 1 FROM chat_messages m WHERE m.peer_id=chat_summaries.peer_id)
    ''');
    destination.execute('COMMIT');
    return added;
  } catch (_) {
    destination.execute('ROLLBACK');
    rethrow;
  }
}

/// Chat-owned recovery before runtime stores open. The source stays intact;
/// target writes commit together, preserving current payloads and read state.
int mergeChatRecoverySnapshot({
  required String destination,
  required String additional,
  bool onlyNewerMessagesInExistingChats = false,
}) {
  final database = sqlite3.open(destination, uri: true);
  try {
    database.execute('PRAGMA busy_timeout = 5000');
    database.execute('ATTACH DATABASE ? AS additional', [
      Uri.file(additional).replace(queryParameters: {'mode': 'ro'}).toString(),
    ]);
    database.execute('BEGIN IMMEDIATE');
    try {
      final before =
          database.select('SELECT COUNT(*) AS n FROM chat_messages').single['n']
              as int;
      if (onlyNewerMessagesInExistingChats) {
        // Freeze cutoffs before INSERT so source ordering cannot skip rows.
        // Missing/deleted chats and historical deleted rows are not resurrected.
        database.execute('''
          CREATE TEMP TABLE recovery_cutoffs AS
          SELECT s.peer_id, MAX(m.timestamp_ms) AS cutoff
          FROM chat_summaries s JOIN chat_messages m ON m.peer_id = s.peer_id
          GROUP BY s.peer_id
        ''');
      } else {
        database.execute('''
        INSERT OR IGNORE INTO chat_summaries
          (peer_id, name, unread_count, messages_loaded, has_more_messages, last_message_json, updated_at_ms)
        SELECT peer_id, name, unread_count, messages_loaded, has_more_messages, last_message_json, updated_at_ms
        FROM additional.chat_summaries
      ''');
      }
      database.execute('''
        INSERT INTO chat_messages(message_id, peer_id, timestamp_ms, payload_json)
        SELECT message_id, peer_id, timestamp_ms, payload_json FROM additional.chat_messages a
        WHERE ${onlyNewerMessagesInExistingChats ? 'EXISTS (SELECT 1 FROM recovery_cutoffs c WHERE c.peer_id = a.peer_id AND a.timestamp_ms > c.cutoff)' : '1'}
        ON CONFLICT(peer_id, message_id) DO UPDATE SET payload_json =
          json_set(chat_messages.payload_json, '\$.isRead', json('true'))
        WHERE json_extract(excluded.payload_json, '\$.isRead') = 1
      ''');
      final hasLedger = database
          .select(
            "SELECT name FROM additional.sqlite_master WHERE name = 'delivered_envelopes'",
          )
          .isNotEmpty;
      if (hasLedger) {
        database.execute('''
          INSERT OR IGNORE INTO delivered_envelopes(envelope_id, delivered_at_ms)
          SELECT envelope_id, delivered_at_ms FROM additional.delivered_envelopes
        ''');
        database.execute('''
          DELETE FROM delivered_envelopes WHERE envelope_id IN (
            SELECT envelope_id FROM delivered_envelopes ORDER BY delivered_at_ms DESC LIMIT -1 OFFSET 5000
          )
        ''');
      }
      database.execute('''
        UPDATE chat_summaries SET unread_count = (
          SELECT COUNT(*) FROM chat_messages m
          WHERE m.peer_id = chat_summaries.peer_id
            AND json_extract(m.payload_json, '\$.incoming') = 1
            AND COALESCE(json_extract(m.payload_json, '\$.isRead'), 1) = 0
        )
      ''');
      database.execute('''
        UPDATE chat_summaries SET
          last_message_json = (SELECT payload_json FROM chat_messages m
            WHERE m.peer_id = chat_summaries.peer_id ORDER BY timestamp_ms DESC, id DESC LIMIT 1),
          updated_at_ms = (SELECT MAX(timestamp_ms) FROM chat_messages m
            WHERE m.peer_id = chat_summaries.peer_id)
        WHERE EXISTS (SELECT 1 FROM chat_messages m WHERE m.peer_id = chat_summaries.peer_id)
      ''');
      final after =
          database.select('SELECT COUNT(*) AS n FROM chat_messages').single['n']
              as int;
      database.execute('COMMIT');
      database.execute('DETACH DATABASE additional');
      return after - before;
    } catch (_) {
      database.execute('ROLLBACK');
      rethrow;
    }
  } finally {
    database.close();
  }
}
