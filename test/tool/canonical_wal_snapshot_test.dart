// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import '../../tool/canonical_recovery_audit.dart';
import '../../tool/canonical_wal_snapshot.dart';

void main() {
  late Directory root;
  late Database writer;
  final key = '2' * 64;
  late File main;
  Map<String, String> bytes() => {
    for (final file in root.listSync(recursive: true).whereType<File>())
      file.path: sha256.convert(file.readAsBytesSync()).toString(),
  };
  setUp(() async {
    root = await Directory.systemTemp.createTemp('cipher-wal-audit-');
    root = Directory(root.resolveSymbolicLinksSync());
    main = File('${root.path}/${CanonicalDatabase.relativePath}');
    main.parent.createSync();
    writer = sqlite3.open(main.path);
    CanonicalDatabase.configure(writer, key);
    writer.execute(
      'CREATE TABLE canonical_storage_migration(version INTEGER PRIMARY KEY, phase TEXT)',
    );
    writer.execute(
      "INSERT INTO canonical_storage_migration VALUES(2,'complete')",
    );
    writer.execute(
      'CREATE TABLE chat_messages(id INTEGER PRIMARY KEY, payload TEXT)',
    );
    writer.execute('CREATE TABLE chat_summaries(id INTEGER PRIMARY KEY)');
    writer.execute("INSERT INTO chat_messages VALUES(1,'PRIVATE_CANARY')");
    writer.execute('PRAGMA journal_mode=WAL');
    writer.execute('PRAGMA wal_autocheckpoint=0');
    writer.execute("INSERT INTO chat_messages VALUES(2,'WAL_ONLY_CANARY')");
  });
  tearDown(() async {
    writer.close();
    await root.delete(recursive: true);
  });

  test(
    'SQLCipher committed WAL-only row read in RAM; disk bytes unchanged',
    () {
      final before = bytes();
      final report = <String, Object>{};
      final counts = CanonicalRecoveryAudit(
        root: root,
        key: key,
      ).readCanonicalCounts(allowWalSnapshot: true, output: report);
      expect(counts['canonical_messages'], 2);
      expect(report['read_mode'], 'ram_committed_wal');
      expect(report['wal_commits'], greaterThan(0));
      expect(bytes(), before);
      expect(
        writer.select('SELECT count(*) AS n FROM chat_messages').single['n'],
        2,
      );
    },
  );

  test(
    'ordinary immutable audit still rejects WAL without explicit capability',
    () {
      final before = bytes();
      expect(
        () =>
            CanonicalRecoveryAudit(root: root, key: key).readCanonicalCounts(),
        throwsA(isA<StateError>()),
      );
      expect(bytes(), before);
    },
  );

  test('SQLCipher WAL page-one schema and DB growth preserve source bytes', () {
    writer.execute('CREATE TABLE wal_schema_canary(value TEXT)');
    writer.execute(
      "INSERT INTO wal_schema_canary VALUES('PRIVATE_SCHEMA_CANARY')",
    );
    writer.execute('PRAGMA user_version=7');
    final before = bytes();
    final snapshot = CanonicalWalSnapshot.open(main: main, key: key);
    try {
      CanonicalRecoveryAudit.integrity(snapshot.database);
      expect(
        snapshot.database.select('PRAGMA user_version').single.values.first,
        7,
      );
      expect(
        snapshot.database
            .select('SELECT count(*) AS n FROM wal_schema_canary')
            .single['n'],
        1,
      );
      expect(
        snapshot.info.pages * snapshot.info.pageSize,
        greaterThan(main.lengthSync()),
      );
    } finally {
      snapshot.close();
    }
    expect(bytes(), before);
  });

  test('header/frame checksums, truncation, unknown magic fail closed', () {
    final wal = File('${main.path}-wal').readAsBytesSync();
    for (final offset in [0, 24, 32 + 24]) {
      final corrupt = Uint8List.fromList(wal);
      corrupt[offset] ^= 1;
      expect(
        () => CanonicalWalSnapshot.validateWal(corrupt),
        throwsA(isA<CanonicalRelocationFailure>()),
      );
    }
    expect(
      () => CanonicalWalSnapshot.validateWal(
        Uint8List.sublistView(wal, 0, wal.length - 1),
      ),
      throwsA(isA<CanonicalRelocationFailure>()),
    );
  });

  test(
    'old-salt trailing frames are inactive and never replace committed pages',
    () {
      final wal = File('${main.path}-wal').readAsBytesSync();
      final info = CanonicalWalSnapshot.validateWal(wal);
      final frame = Uint8List.fromList(
        wal.sublist(32, 32 + info.pageSize + 24),
      );
      frame[8] ^= 1;
      final tail = Uint8List.fromList([...wal, ...frame]);
      final parsed = CanonicalWalSnapshot.validateWal(tail);
      expect(parsed.lastCommit, info.lastCommit);
      expect(parsed.inactiveTail, 1);
    },
  );

  test(
    'wrong key does not modify sources and valid audit works afterwards',
    () {
      final before = bytes();
      expect(
        () => CanonicalRecoveryAudit(
          root: root,
          key: '4' * 64,
        ).readCanonicalCounts(allowWalSnapshot: true),
        throwsA(isA<StateError>()),
      );
      expect(bytes(), before);
      expect(
        CanonicalRecoveryAudit(
          root: root,
          key: key,
        ).readCanonicalCounts(allowWalSnapshot: true)['canonical_messages'],
        2,
      );
      expect(bytes(), before);
    },
  );

  test('source changes during capture defer without checkpoint or cleanup', () {
    late Map<String, String> changed;
    expect(
      () => CanonicalWalSnapshot.open(
        main: main,
        key: key,
        afterCapture: () {
          writer.execute(
            "INSERT INTO chat_messages VALUES(3,'NEW_COMMIT_CANARY')",
          );
          changed = bytes();
        },
      ),
      throwsA(
        isA<CanonicalRelocationFailure>().having(
          (failure) => failure.diagnosticReason,
          'reason',
          DiagnosticReason.databaseBusy,
        ),
      ),
    );
    expect(bytes(), changed);
  });

  test('oversized ciphertext source is refused before reading its bytes', () {
    final oversized = File('${root.path}/oversized.sqlite');
    final handle = oversized.openSync(mode: FileMode.write);
    try {
      handle.truncateSync(CanonicalWalSnapshot.maxBytes + 1);
    } finally {
      handle.closeSync();
    }
    File(
      '${oversized.path}-wal',
    ).writeAsBytesSync(File('${main.path}-wal').readAsBytesSync());
    expect(
      () => CanonicalWalSnapshot.open(main: oversized, key: key),
      throwsA(
        isA<CanonicalRelocationFailure>().having(
          (failure) => failure.diagnosticReason,
          'reason',
          DiagnosticReason.boundedStateLimitExceeded,
        ),
      ),
    );
  });

  test(
    'stage/journal residue and symlink inputs cannot select a fresh image',
    () {
      final stage = File('${main.path}.stage')
        ..writeAsStringSync('PRIVATE_CANARY');
      final before = bytes();
      expect(
        () => CanonicalWalSnapshot.open(main: main, key: key),
        throwsA(isA<CanonicalRelocationFailure>()),
      );
      expect(bytes(), before);
      stage.deleteSync();
      final link = Link('${root.path}/linked.sqlite')..createSync(main.path);
      expect(
        () => CanonicalWalSnapshot.open(main: File(link.path), key: key),
        throwsA(isA<CanonicalRelocationFailure>()),
      );
    },
  );
}
