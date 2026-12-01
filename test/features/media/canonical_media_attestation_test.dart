// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/media/infrastructure/canonical_media_store.dart';
import 'package:sqlite3/sqlite3.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  int writes = 0;
  bool unavailable = false;
  Completer<void>? pending;
  @override
  Future<String?> read(String key) async {
    await pending?.future;
    if (unavailable) throw StateError('SENSITIVE synthetic platform error');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Secrets secrets;
  late CanonicalMediaStore owner;
  late String object;
  String getPath() => '${root.path}/${CanonicalDatabase.relativePath}';
  Database database() {
    final db = sqlite3.open(getPath());
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  Map<String, String> snapshot() => {
    for (final file in root.listSync(recursive: true).whereType<File>())
      file.path: base64Encode(file.readAsBytesSync()),
  };
  setUp(() async {
    root = await Directory.systemTemp.createTemp('attestation-fixture-');
    secrets = _Secrets();
    final storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
    );
    try {
      await storage.init();
      object = await storage.saveMediaBytes(
        peerId: 'synthetic-peer',
        messageId: 'synthetic-message',
        fileName: 'synthetic.bin',
        bytes: [1, 2, 3],
      );
    } finally {
      await storage.dispose();
    }
    owner = CanonicalMediaStore(
      root: root,
      databasePath: getPath(),
      databaseKey: secrets.values[CanonicalDatabase.keyName],
      secrets: secrets,
      nativeCrypto: false,
    );
  });
  tearDown(() async {
    await owner.dispose();
    await root.delete(recursive: true);
  });

  test(
    'headless media bootstrap classifies missing native protection without secrets or writes',
    () async {
      await ApplicationPersistence.initialize(
        directory: Directory('${root.path}/secure_storage'),
      );
      addTearDown(ApplicationPersistence.resetForTesting);
      final before = snapshot();
      final writes = secrets.writes;
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
        processRole: DiagnosticProcessRole.nse,
      ).context();
      final failure = MissingPluginException('SENSITIVE path token payload');
      final media = CanonicalMediaStore(
        root: root,
        databasePath: getPath(),
        databaseKey: secrets.values[CanonicalDatabase.keyName],
        secrets: secrets,
        nativeCrypto: false,
        prepareTemporaryBase: () async => throw failure,
      );
      try {
        await expectLater(
          context.run(() => media.initialize(foreground: false)),
          throwsA(same(failure)),
        );
      } finally {
        await media.dispose();
      }
      final records = lines.map((line) => jsonDecode(line) as Map).toList();
      for (final checkpoint in [
        'media_bootstrap_key',
        'media_bootstrap_schema',
      ]) {
        expect(
          records
              .where((r) => r['checkpoint'] == checkpoint)
              .map((r) => r['result']),
          ['start', 'success'],
        );
      }
      for (final checkpoint in [
        'media_temporary_protection',
        'media_temporary_runtime',
      ]) {
        final events = records
            .where((r) => r['checkpoint'] == checkpoint)
            .toList();
        expect(events.map((r) => r['result']), ['start', 'failed']);
        expect(events.last['reason_code'], 'plugin_unavailable');
      }
      expect(
        records.every(
          (r) =>
              r['operation_id'] == context.operationId &&
              r['run_id'] == context.runId &&
              r['process_role'] == 'nse',
        ),
        isTrue,
      );
      expect(lines.join(), isNot(contains('SENSITIVE')));
      expect(lines.join(), isNot(contains(root.path)));
      for (final secret in secrets.values.values) {
        expect(lines.join(), isNot(contains(secret)));
      }
      expect(secrets.writes, writes);
      expect(snapshot(), before);
    },
  );

  test(
    'authenticated DB and media, immutable read and zero key/state writes',
    () async {
      final before = snapshot();
      final writes = secrets.writes;
      final probe = CanonicalDatabase.openForAttestation(
        root: root,
        key: secrets.values[CanonicalDatabase.keyName]!,
        maxBytes: 256 * 1024 * 1024,
      );
      probe.close();
      final result = await owner.attest();
      expect(result.status, 'complete');
      expect(result.counts['authenticatedDatabases'], 1);
      expect(result.counts['authenticatedObjects'], 1);
      expect(result.counts['checkedReferences'], greaterThan(0));
      expect(result.counts['orphanReferences'] ?? 0, 0);
      expect(snapshot(), before);
      expect(secrets.writes, writes);
      final connection = CanonicalDatabase.openForAttestation(
        root: root,
        key: secrets.values[CanonicalDatabase.keyName]!,
        maxBytes: 256 * 1024 * 1024,
      );
      try {
        expect(
          () => connection.execute('DELETE FROM media_objects'),
          throwsA(isA<SqliteException>()),
        );
      } finally {
        connection.close();
      }
      expect(snapshot(), before);
    },
  );

  test('corrupt encrypted object is invalid and preserved', () async {
    final file = File(object);
    final bytes = file.readAsBytesSync();
    bytes[bytes.length - 1] ^= 1;
    file.writeAsBytesSync(bytes);
    final before = snapshot();
    final result = await owner.attest();
    expect(result.status, 'complete');
    expect(result.counts['invalidObjects'], 1);
    expect(result.counts['authenticatedObjects'] ?? 0, 0);
    expect(snapshot(), before);
  });

  test(
    'missing object is distinguished from orphan index references',
    () async {
      File(object).deleteSync();
      final result = await owner.attest();
      expect(result.counts['missingObjects'], 1);
      expect(result.counts['orphanReferences'] ?? 0, 0);
    },
  );

  test('orphan, shared and pending recovery references are counted', () async {
    final db = database();
    try {
      final id = db.select('SELECT id FROM media_objects').single['id'];
      db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
        '_migration_recovery',
        'recovery',
        id,
        '',
        'recovery_evidence',
      ]);
      db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
        'second-owner',
        'shared',
        id,
        '',
        'attachment',
      ]);
      db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
        'orphan-owner',
        'orphan',
        '00000000000000000000000000000000',
        '',
        'attachment',
      ]);
    } finally {
      db.close();
    }
    final before = snapshot();
    final result = await owner.attest();
    expect(result.counts['authenticatedObjects'], 1);
    expect(result.counts['orphanReferences'], 1);
    expect(result.counts['pendingRecoveryReferences'], 1);
    expect(result.counts['checkedReferences'], greaterThanOrEqualTo(4));
    expect(snapshot(), before);
  });

  for (final column in ['size', 'digest']) {
    test('incorrect indexed $column is rejected without mutation', () async {
      final db = database();
      try {
        db.execute('UPDATE media_objects SET $column=?', [
          column == 'size' ? 4 : '0' * 64,
        ]);
      } finally {
        db.close();
      }
      final before = snapshot();
      final result = await owner.attest();
      expect(result.counts['invalidObjects'], 1);
      expect(snapshot(), before);
    });
  }

  for (final suffix in ['-wal', '-shm', '-journal', '.stage']) {
    test(
      'existing $suffix blocks immutable verification and is preserved',
      () async {
        File('${getPath()}$suffix').writeAsBytesSync([1, 2, 3]);
        final before = snapshot();
        final result = await owner.attest();
        expect(result.status, 'unavailable');
        expect(result.counts['authenticatedDatabases'] ?? 0, 0);
        expect(snapshot(), before);
      },
    );
  }

  test(
    'bounded bytes and rows never turn partial traversal into PASS',
    () async {
      expect((await owner.attest(maxBytes: 1)).status, 'unavailable');
      expect((await owner.attest(maxRows: 1)).status, 'incomplete');
      expect(() => owner.attest(maxObjects: 0), throwsArgumentError);
    },
  );

  test('object traversal cap never creates false orphan evidence', () async {
    final db = database();
    try {
      db.execute('INSERT INTO media_objects VALUES (?, ?, ?, ?, ?, ?, ?)', [
        '00000000000000000000000000000000',
        '',
        '',
        '',
        0,
        '0' * 64,
        1,
      ]);
    } finally {
      db.close();
    }
    final result = await owner.attest(maxObjects: 1);
    expect(result.status, 'incomplete');
    expect(result.counts['orphanReferences'] ?? 0, 0);
  });

  test(
    'missing, inaccessible and wrong secrets never regenerate or disclose',
    () async {
      final saved = Map.of(secrets.values);
      final before = snapshot();
      final writes = secrets.writes;
      for (final mode in ['missing', 'unavailable', 'wrong']) {
        secrets.values
          ..clear()
          ..addAll(saved);
        secrets.unavailable = mode == 'unavailable';
        if (mode == 'missing') secrets.values.clear();
        if (mode == 'wrong') {
          secrets.values[CanonicalDatabase.keyName] = '0' * 64;
        }
        final result = await owner.attest();
        expect(result.status, 'unavailable');
        final report = jsonEncode(result.toJson());
        for (final private in [
          ...saved.values,
          root.path,
          'SENSITIVE',
          'synthetic',
        ]) {
          expect(report, isNot(contains(private)));
        }
        expect(snapshot(), before);
        expect(secrets.writes, writes);
      }
    },
  );

  test('cancel and deadline stop a pending secure-store read', () async {
    final before = snapshot();
    secrets.pending = Completer<void>();
    final cancel = StreamController<void>();
    try {
      final pending = owner.attest(cancellation: cancel.stream);
      cancel.add(null);
      expect((await pending).status, 'cancelled');
      expect(
        (await owner.attest(timeout: const Duration(milliseconds: 5))).status,
        'timeout',
      );
      expect(snapshot(), before);
    } finally {
      secrets.pending!.complete();
      await cancel.close();
    }
  });

  test(
    'concurrent attestations do not share mutable state or create leases',
    () async {
      final before = snapshot();
      final results = await Future.wait([owner.attest(), owner.attest()]);
      expect(results.map((result) => result.status), everyElement('complete'));
      expect(
        results.map((result) => result.counts['authenticatedObjects']),
        everyElement(1),
      );
      expect(snapshot(), before);
    },
  );

  test('migration validator rejects indexed size mismatch', () async {
    await ApplicationPersistence.initialize(
      directory: Directory('${root.path}/secure_storage'),
    );
    addTearDown(ApplicationPersistence.resetForTesting);
    await owner.initialize(foreground: true);
    final db = database();
    try {
      db.execute('UPDATE media_objects SET size=size+1');
    } finally {
      db.close();
    }
    await expectLater(owner.validateMigration(), throwsFormatException);
  });

  test(
    'missing DB and disposed owner fail without creating canonical state',
    () async {
      File(getPath()).renameSync('${getPath()}.saved');
      final before = snapshot();
      expect((await owner.attest()).status, 'unavailable');
      expect(snapshot(), before);
      await owner.dispose();
      expect((await owner.attest()).status, 'unavailable');
    },
  );
}
