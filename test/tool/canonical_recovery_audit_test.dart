// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/secret_store.dart';
import '../../tool/canonical_recovery_audit.dart';
import '../../tool/inspect_private_storage.dart';

class _ReadOnlySecrets implements SecretStore {
  _ReadOnlySecrets(this.key);
  final String? key;
  int writes = 0;
  @override
  Future<String?> read(String name) async {
    if (name != CanonicalDatabase.keyName) throw StateError('Unexpected key');
    return key;
  }

  @override
  Future<void> write(String name, String value) async {
    writes++;
    throw StateError('Writes forbidden');
  }

  @override
  Future<void> delete(String name) async {
    writes++;
    throw StateError('Deletes forbidden');
  }
}

void main() {
  late Directory root;
  final key = '2' * 64;
  Database create(String path, {bool encrypted = true}) {
    File(path).parent.createSync(recursive: true);
    final db = sqlite3.open(path);
    if (encrypted) CanonicalDatabase.configure(db, key);
    db.execute(
      'CREATE TABLE chat_messages(peer_id TEXT,message_id TEXT,payload_json TEXT)',
    );
    db.execute('CREATE TABLE chat_summaries(peer_id TEXT)');
    db.execute('INSERT INTO chat_messages VALUES(?,?,?)', [
      'safe-peer',
      'same',
      jsonEncode({'text': 'PRIVATE_CANARY'}),
    ]);
    return db;
  }

  void archiveLegacy({bool wal = false}) {
    final plain = '${root.path}/test-plain.sqlite';
    final db = create(plain, encrypted: false);
    if (wal) {
      db.execute('PRAGMA journal_mode=WAL');
      db.execute('PRAGMA wal_autocheckpoint=0');
    }
    db.execute('INSERT INTO chat_messages VALUES(?,?,?)', [
      'safe-peer',
      'missing',
      jsonEncode({'text': 'PRIVATE_CANARY_2'}),
    ]);
    final archive = sqlite3.open(
      '${root.path}/database/rollback-recovery-v1/files.sqlite',
    );
    CanonicalDatabase.configure(archive, key);
    archive.execute('CREATE TABLE recovery_phase(phase TEXT)');
    archive.execute("INSERT INTO recovery_phase VALUES('complete')");
    archive.execute(
      'CREATE TABLE recovery_files(path TEXT,size INTEGER,digest TEXT,secret_slot TEXT,bytes BLOB,cleaned INTEGER)',
    );
    for (final suffix in ['', '-wal', '-shm']) {
      final file = File('$plain$suffix');
      if (!file.existsSync()) continue;
      final bytes = file.readAsBytesSync();
      archive.execute('INSERT INTO recovery_files VALUES(?,?,?,?,?,1)', [
        'sqlite/peerlink_chat.sqlite$suffix',
        bytes.length,
        sha256.convert(bytes).toString(),
        null,
        bytes,
      ]);
    }
    archive.close();
    db.close();
    File(plain).deleteSync();
  }

  setUp(() async {
    root = Directory(
      (await Directory.systemTemp.createTemp(
        'recovery-audit-',
      )).resolveSymbolicLinksSync(),
    );
    final target = create('${root.path}/${CanonicalDatabase.relativePath}');
    target.execute(
      'CREATE TABLE canonical_storage_migration(version INTEGER, phase TEXT)',
    );
    target.execute(
      "INSERT INTO canonical_storage_migration VALUES(2,'complete')",
    );
    target.close();
    for (final n in [0, 6]) {
      final db = create('${root.path}/database/recovery/source-$n.sqlite');
      db.execute('INSERT INTO chat_messages VALUES(?,?,?)', [
        'safe-peer',
        'missing',
        jsonEncode({'filePath': 'PRIVATE_MEDIA_CANARY'}),
      ]);
      db.close();
    }
    Directory('${root.path}/database/rollback-recovery-v1').createSync();
  });
  tearDown(() async => root.delete(recursive: true));

  for (final scenario in [
    'complete',
    'wrong_key',
    'missing_key',
    'sidecar',
    'log_failure',
    'missing_journal_row',
    'missing_journal_table',
    'duplicate_journal',
    'incomplete_journal',
    'empty_messages',
    'foreign_key_failure',
    'missing_chat_table',
    'wal_snapshot',
  ]) {
    test('private immutable counts: $scenario', () async {
      if (scenario == 'wal_snapshot') {
        final writer = sqlite3.open(
          '${root.path}/${CanonicalDatabase.relativePath}',
        );
        CanonicalDatabase.configure(writer, key);
        writer.execute('PRAGMA journal_mode=WAL');
        writer.execute('PRAGMA wal_autocheckpoint=0');
        writer.execute('INSERT INTO chat_messages VALUES(?,?,?)', [
          'safe-peer',
          'wal-only',
          jsonEncode({'text': 'PRIVATE_CANARY'}),
        ]);
        addTearDown(writer.close);
      }
      if (const [
        'missing_journal_row',
        'missing_journal_table',
        'duplicate_journal',
        'incomplete_journal',
        'empty_messages',
        'foreign_key_failure',
        'missing_chat_table',
      ].contains(scenario)) {
        final db = sqlite3.open(
          '${root.path}/${CanonicalDatabase.relativePath}',
        );
        try {
          CanonicalDatabase.configure(db, key);
          switch (scenario) {
            case 'missing_journal_row':
              db.execute('DELETE FROM canonical_storage_migration');
            case 'missing_journal_table':
              db.execute('DROP TABLE canonical_storage_migration');
            case 'duplicate_journal':
              db.execute(
                "INSERT INTO canonical_storage_migration VALUES(2,'complete')",
              );
            case 'incomplete_journal':
              db.execute(
                "UPDATE canonical_storage_migration SET phase='staging'",
              );
            case 'empty_messages':
              db.execute('DELETE FROM chat_messages');
            case 'foreign_key_failure':
              db.execute('PRAGMA foreign_keys=OFF');
              db.execute('CREATE TABLE audit_parent(id INTEGER PRIMARY KEY)');
              db.execute(
                'CREATE TABLE audit_child(id INTEGER REFERENCES audit_parent(id))',
              );
              db.execute('INSERT INTO audit_child VALUES(1)');
            case 'missing_chat_table':
              db.execute('DROP TABLE chat_summaries');
          }
        } finally {
          db.close();
        }
      }
      if (scenario == 'sidecar') {
        File(
          '${root.path}/${CanonicalDatabase.relativePath}-wal',
        ).writeAsStringSync('PRIVATE_CANARY');
      }
      Map<String, String> snapshot() => {
        for (final f in root.listSync(recursive: true).whereType<File>())
          f.path: sha256.convert(f.readAsBytesSync()).toString(),
      };
      final before = snapshot();
      final secrets = _ReadOnlySecrets(
        scenario == 'missing_key'
            ? null
            : scenario == 'wrong_key'
            ? '4' * 64
            : key,
      );
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: lines.add,
        file: (_) {
          if (scenario == 'log_failure') throw StateError('PRIVATE_CANARY');
        },
        enabled: (_) => true,
      ).context();
      final report = await inspectPrivateCanonical(
        rootResolver: () async => root,
        secrets: secrets,
        context: context,
        allowWalSnapshot: scenario == 'wal_snapshot',
      );
      expect(
        report['status'],
        const [
              'complete',
              'log_failure',
              'empty_messages',
              'wal_snapshot',
            ].contains(scenario)
            ? 'PASS'
            : 'FAIL',
      );
      if (report['status'] == 'PASS') {
        expect(
          report['canonical_messages'],
          scenario == 'empty_messages'
              ? 0
              : scenario == 'wal_snapshot'
              ? 2
              : 1,
        );
        expect(report['canonical_chats'], 0);
        expect(report['audit_step'], 'complete');
        if (scenario == 'wal_snapshot') {
          expect(report['read_mode'], 'ram_committed_wal');
          expect(report['wal_commits'], greaterThan(0));
        }
      }
      if (scenario.startsWith('missing_journal')) {
        expect(
          report['reason_code'],
          DiagnosticReason.canonicalEvidenceMissing.name,
        );
        expect(report['audit_step'], 'journal');
        expect(report['migration_journal'], 'missing');
        expect(report['canonical_messages'], 1);
        expect(report['sqlcipher_integrity'], 'PASS');
      }
      if (scenario == 'duplicate_journal') {
        expect(report['reason_code'], DiagnosticReason.integrityFailure.name);
        expect(report['audit_step'], 'journal');
        expect(report['migration_journal'], 'conflict');
        expect(report['canonical_messages'], 1);
      }
      if (scenario == 'incomplete_journal') {
        expect(report['reason_code'], DiagnosticReason.migrationDeferred.name);
        expect(report['audit_step'], 'journal');
        expect(report['migration_journal'], 'incomplete');
        expect(report['canonical_messages'], 1);
      }
      if (scenario == 'sidecar') expect(report['audit_step'], 'sidecars');
      if (scenario == 'sidecar') {
        expect(report['reason_code'], DiagnosticReason.migrationDeferred.name);
      }
      if (scenario == 'wrong_key') expect(report['audit_step'], 'key');
      if (scenario == 'foreign_key_failure') {
        expect(report['audit_step'], 'integrity');
        expect(report['reason_code'], DiagnosticReason.integrityFailure.name);
        expect(report.containsKey('canonical_messages'), false);
      }
      if (scenario == 'missing_chat_table') {
        expect(report['audit_step'], 'chatCount');
        expect(report['reason_code'], DiagnosticReason.databaseFailure.name);
        expect(report['canonical_messages'], 1);
      }
      expect(snapshot(), before);
      expect(secrets.writes, 0);
      final safe = '${jsonEncode(report)}${lines.join()}';
      for (final value in [root.path, key, 'PRIVATE_CANARY', 'safe-peer']) {
        expect(safe, isNot(contains(value)));
      }
      final events = lines
          .where((line) => line.startsWith('{'))
          .map(jsonDecode)
          .whereType<Map>();
      expect(events, isNotEmpty);
      expect(events.map((event) => event['operation_id']).toSet(), {
        context.operationId,
      });
      expect(events.map((event) => event['run_id']).toSet(), {context.runId});
    });
  }

  for (final wal in [false, true]) {
    test('read-only encrypted sources and in-RAM rollback WAL=$wal', () {
      archiveLegacy(wal: wal);
      final before = {
        for (final f in root.listSync(recursive: true).whereType<File>())
          f.path: f.readAsBytesSync(),
      };
      final result = CanonicalRecoveryAudit(root: root, key: key).run();
      expect((result['snapshot_0'] as Map)['missing_messages'], 1);
      expect((result['snapshot_6'] as Map)['missing_media_messages'], 1);
      expect((result['rollback_messages'] as Map)['missing_messages'], 1);
      expect((result['rollback_messages'] as Map)['messages'], 2);
      expect((result['rollback_archive'] as Map)['nonempty_wal'], wal);
      expect(jsonEncode(result), isNot(contains('PRIVATE')));
      expect(jsonEncode(result), isNot(contains('safe-peer')));
      expect(jsonEncode(result), isNot(contains(root.path)));
      final after = {
        for (final f in root.listSync(recursive: true).whereType<File>())
          f.path: f.readAsBytesSync(),
      };
      expect(after, before);
    });
  }
  test('wrong key fails without source changes', () {
    final before = File(
      '${root.path}/${CanonicalDatabase.relativePath}',
    ).readAsBytesSync();
    expect(
      () => CanonicalRecoveryAudit(root: root, key: '3' * 64).run(),
      throwsStateError,
    );
    expect(
      File('${root.path}/${CanonicalDatabase.relativePath}').readAsBytesSync(),
      before,
    );
  });
}
