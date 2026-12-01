// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/security/secret_store.dart';
import '../../tool/legacy_chat_evidence.dart';
import '../../tool/post_rollback_recovery.dart';
import '../../tool/inspect_private_storage.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  final reads = <String>[];
  bool failLegacy = false;
  int mutations = 0;
  @override
  Future<String?> read(String key) async {
    reads.add(key);
    if (failLegacy && key == LegacyChatEvidence.box) {
      throw StateError('PRIVATE_KEYCHAIN_CANARY');
    }
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    mutations++;
    throw StateError('Write forbidden');
  }

  @override
  Future<void> delete(String key) async {
    mutations++;
    throw StateError('Delete forbidden');
  }
}

void main() {
  test(
    'JSON evidence separates message objects from previews and hides data',
    () {
      final report = LegacyChatEvidence.jsonObjects(
        jsonEncode({
          'PRIVATE_PEER_CANARY': {
            'messages': [
              {'text': 'PRIVATE_MESSAGE_CANARY'},
              {'text': 'PRIVATE_SECOND_CANARY'},
              null,
            ],
            'lastMessage': {'text': 'PRIVATE_PREVIEW_CANARY'},
          },
          'other': {
            'lastMessage': {'text': 'PRIVATE_PREVIEW_CANARY'},
          },
        }),
      );
      expect(report, {
        'present': true,
        'chat_objects': 2,
        'message_objects': 2,
        'preview_objects': 2,
      });
      expect(jsonEncode(report), isNot(contains('PRIVATE_')));
      expect(LegacyChatEvidence.jsonObjects(null), {'present': false});
      expect(LegacyChatEvidence.jsonObjects('{}')['present'], true);
      expect(
        () => LegacyChatEvidence.jsonObjects('[]'),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(() => LegacyChatEvidence.jsonObjects('{'), throwsFormatException);
      expect(
        () => LegacyChatEvidence.jsonObjects(
          ' ' * (LegacyChatEvidence.maxCharacters + 1),
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
    },
  );

  test(
    'query-only aggregate sees legacy nodes without materializing values',
    () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      expect(LegacyChatEvidence.canonical(db), {'present': false});
      db.execute(
        'CREATE TABLE application_state_nodes('
        'box TEXT,path TEXT,kind TEXT,value_json TEXT,PRIMARY KEY(box,path))',
      );
      void node(List<Object> path, String kind) =>
          db.execute('INSERT INTO application_state_nodes VALUES(?,?,?,?)', [
            LegacyChatEvidence.box,
            jsonEncode(path),
            kind,
            'PRIVATE_VALUE_CANARY',
          ]);
      node([], 'map');
      node(['PRIVATE_PEER_CANARY'], 'map');
      node(['PRIVATE_PEER_CANARY', 'messages'], 'list');
      node(['PRIVATE_PEER_CANARY', 'messages', 0], 'map');
      node(['PRIVATE_PEER_CANARY', 'messages', 0, 'text'], 'value');
      node(['PRIVATE_PEER_CANARY', 'lastMessage'], 'map');
      db.execute('PRAGMA query_only=ON');
      final report = LegacyChatEvidence.canonical(db);
      expect(report, {
        'present': true,
        'chat_objects': 1,
        'message_objects': 1,
        'preview_objects': 1,
      });
      expect(jsonEncode(report), isNot(contains('PRIVATE_')));
      expect(
        db
            .select('SELECT count(*) AS n FROM application_state_nodes')
            .single['n'],
        6,
      );
    },
  );

  test('invalid canonical container fails instead of claiming absence', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute(
      'CREATE TABLE application_state_nodes(box TEXT,path TEXT,kind TEXT)',
    );
    db.execute('INSERT INTO application_state_nodes VALUES(?,?,?)', [
      LegacyChatEvidence.box,
      '[]',
      'list',
    ]);
    expect(
      () => LegacyChatEvidence.canonical(db),
      throwsA(isA<DiagnosticFailure>()),
    );
    db.execute("UPDATE application_state_nodes SET kind='map'");
    db.execute('INSERT INTO application_state_nodes VALUES(?,?,?)', [
      LegacyChatEvidence.box,
      'PRIVATE_BAD_PATH',
      'map',
    ]);
    expect(
      () => LegacyChatEvidence.canonical(db),
      throwsA(isA<DiagnosticFailure>()),
    );
  });

  for (final fail in [false, true]) {
    test(
      'operator: empty SQL and legacy evidence; Keychain failure=$fail',
      () async {
        final root = Directory(
          Directory.systemTemp
              .createTempSync('legacy-audit-')
              .resolveSymbolicLinksSync(),
        );
        addTearDown(() => root.deleteSync(recursive: true));
        final file = File('${root.path}/${CanonicalDatabase.relativePath}');
        file.parent.createSync(recursive: true);
        final key = '9' * 64;
        final db = sqlite3.open(file.path);
        CanonicalDatabase.configure(db, key);
        db.execute('CREATE TABLE chat_messages(peer_id TEXT)');
        db.execute('CREATE TABLE chat_summaries(peer_id TEXT)');
        db.execute(
          'CREATE TABLE canonical_storage_migration(version INTEGER,phase TEXT)',
        );
        db.execute(
          "INSERT INTO canonical_storage_migration VALUES(2,'complete')",
        );
        db.execute(
          'CREATE TABLE application_state_nodes(box TEXT,path TEXT,kind TEXT)',
        );
        db.execute('INSERT INTO application_state_nodes VALUES(?,?,?)', [
          LegacyChatEvidence.box,
          '[]',
          'map',
        ]);
        db.execute('INSERT INTO application_state_nodes VALUES(?,?,?)', [
          LegacyChatEvidence.box,
          '["PRIVATE_PEER_CANARY"]',
          'map',
        ]);
        db.close();
        final before = file.readAsBytesSync();
        final secrets = _Secrets()..failLegacy = fail;
        secrets.values[CanonicalDatabase.keyName] = key;
        secrets.values[LegacyChatEvidence.box] = jsonEncode({
          'PRIVATE_PEER_CANARY': {
            'messages': [
              {'text': 'PRIVATE_MESSAGE_CANARY'},
            ],
          },
        });
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: lines.add,
          file: lines.add,
          enabled: (_) => true,
        ).context();
        final report = await inspectPrivateCanonical(
          rootResolver: () async => root,
          secrets: secrets,
          context: context,
          inspectLegacyState: true,
        );
        expect(report['status'], fail ? 'FAIL' : 'PASS');
        expect(report['canonical_messages'], 0);
        expect(report['canonical_chats'], 0);
        expect(report['legacy_canonical_chat_objects'], 1);
        if (!fail) expect(report['legacy_keychain_message_objects'], 1);
        expect(report['rollback_legacy_chunk_present'], false);
        expect(report['evidence_step'], fail ? 'legacy_keychain' : 'complete');
        expect(secrets.reads.length, 3);
        expect(secrets.mutations, 0);
        expect(file.readAsBytesSync(), before);
        expect(root.listSync(recursive: true).whereType<File>().length, 1);
        for (final canary in [
          'PRIVATE_PEER_CANARY',
          'PRIVATE_MESSAGE_CANARY',
          'PRIVATE_KEYCHAIN_CANARY',
        ]) {
          expect(jsonEncode([report, lines]), isNot(contains(canary)));
        }
        expect(jsonEncode(lines), contains(context.operationId));
      },
    );
    test(
      'known Keychain aliases only; independent probes; failure=$fail',
      () async {
        final secrets = _Secrets()..failLegacy = fail;
        final slot = PostRollbackRecovery.secretSlotForPath(
          'secure_storage/peerlink.chats.json',
        )!;
        secrets.values[LegacyChatEvidence.box] = '{}';
        secrets.values['$slot.0'] = 'PRIVATE_ARCHIVE_CANARY';
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: lines.add,
          file: lines.add,
          enabled: (_) => true,
        ).context();
        final report = <String, Object>{};
        final failure = await context.run(
          () => LegacyChatEvidence.keychain(
            secrets: secrets,
            context: context,
            output: report,
          ),
        );
        expect(secrets.reads, [LegacyChatEvidence.box, '$slot.0']);
        expect(secrets.mutations, 0);
        expect(report['legacy_keychain_status'], fail ? 'FAIL' : 'PASS');
        expect(report['rollback_legacy_chunk_present'], true);
        expect(report['rollback_legacy_chunk_status'], 'PASS');
        expect(failure == null, !fail);
        expect(jsonEncode([report, lines]), isNot(contains('PRIVATE_')));
        expect(jsonEncode(lines), contains(context.operationId));
        expect(
          PostRollbackRecovery.secretSlotForPath('sqlite/history.sqlite'),
          isNull,
        );
      },
    );
  }
}
