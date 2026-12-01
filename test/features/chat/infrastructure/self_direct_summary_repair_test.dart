import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';

void main() {
  late Directory root;
  late ChatDatabase db;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('peerlink-self-summary-');
    db = ChatDatabase.plaintextForTesting(directory: root.path);
    await db.upsertChatSummary('self-peer', {'name': 'Me'});
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  test('repair deletes only empty self summary and is idempotent', () async {
    await db.upsertChatSummary('remote', {'name': 'Other'});
    expect(await db.deleteEmptySelfDirectSummary('self-peer'), isTrue);
    expect(await db.deleteEmptySelfDirectSummary('self-peer'), isFalse);
    expect(await db.getChatSummaryAsJson('remote'), isNotNull);
  });
  test(
    'preserves all authored history even without a summary preview',
    () async {
      await db.upsertMessage({
        'id': 'historical',
        'peerId': 'self-peer',
        'text': 'retained',
        'incoming': false,
        'timestamp': '2026-10-13T00:00:00Z',
      });
      expect(await db.deleteEmptySelfDirectSummary('self-peer'), isFalse);
      expect(await db.countMessages('self-peer'), 1);
    },
  );
  test('preserves preview evidence without a message row', () async {
    await db.upsertChatSummary('self-peer', {
      'name': 'Me',
      'lastMessage': {'id': 'preview', 'timestamp': '2026-10-13T00:00:00Z'},
    });
    expect(await db.deleteEmptySelfDirectSummary('self-peer'), isFalse);
  });
  for (final ref in {
    'media_references': 'owner',
    'message_attachments': 'peer_id',
    'media_versions': 'owner',
  }.entries) {
    test('preserves orphan ${ref.key}', () async {
      await db.customStatement('CREATE TABLE ${ref.key} (${ref.value} TEXT)');
      await db.customStatement('INSERT INTO ${ref.key} VALUES (?)', [
        'self-peer',
      ]);
      expect(await db.deleteEmptySelfDirectSummary('self-peer'), isFalse);
      expect(await db.getChatSummaryAsJson('self-peer'), isNotNull);
    });
  }
  test('preserves pending queue ownership and recovery evidence', () async {
    await db.customStatement(
      'CREATE TABLE application_state_nodes (box TEXT, path TEXT, value_json TEXT)',
    );
    await db.customStatement(
      'INSERT INTO application_state_nodes VALUES (?, ?, ?)',
      [
        'settings',
        '["reliable.pending_operations.v1","op1","peerId"]',
        '"self-peer"',
      ],
    );
    await db.customStatement('CREATE TABLE recovery_evidence (bytes BLOB)');
    await db.customStatement(
      "INSERT INTO recovery_evidence VALUES (X'012345')",
    );
    expect(await db.deleteEmptySelfDirectSummary('self-peer'), isFalse);
    await db.customStatement('DELETE FROM application_state_nodes');
    expect(await db.deleteEmptySelfDirectSummary('self-peer'), isTrue);
    expect(
      (await db.customSelect('SELECT * FROM recovery_evidence').get()).length,
      1,
    );
  });
  test(
    'own group membership is unrelated; group ownership by self ID is retained',
    () async {
      await db.customStatement(
        'CREATE TABLE application_state_nodes (box TEXT, path TEXT, value_json TEXT)',
      );
      await db.customStatement(
        'INSERT INTO application_state_nodes VALUES (?, ?, ?)',
        [
          'peerlink.group_meta',
          '["state.v1","group:real","memberPeerIds",0]',
          '"self-peer"',
        ],
      );
      expect(await db.deleteEmptySelfDirectSummary('self-peer'), isTrue);
      await db.upsertChatSummary('self-peer', {'name': 'Me'});
      await db.customStatement(
        'INSERT INTO application_state_nodes VALUES (?, ?, ?)',
        ['peerlink.group_meta', '["state.v1","self-peer","isGroup"]', 'true'],
      );
      expect(await db.deleteEmptySelfDirectSummary('self-peer'), isFalse);
    },
  );
  test('does not repair empty or group identity', () async {
    expect(await db.deleteEmptySelfDirectSummary(''), isFalse);
    expect(await db.deleteEmptySelfDirectSummary('group:local'), isFalse);
  });
}
