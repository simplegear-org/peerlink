// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/platform/shared_storage_access.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/shared_secret_promotion.dart';
import 'package:peerlink/features/media/infrastructure/canonical_media_store.dart';
import 'package:peerlink/features/media/infrastructure/encrypted_media_format.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../fixtures/storage_3143/legacy_fixture.dart';
import '../../support/relocation_file_fault.dart';
import '../../support/sqlcipher_fault_vfs.dart';
import '../../../tool/inspect_ios_nse_stage3.dart';
import 'package:peerlink/app/composition/ios_nse_admission_composition.dart';
import 'package:peerlink/app/composition/ios_nse_production_catchup_composition.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/security/identity_service.dart';

class _PreflightAccess implements SharedStorageAccess, SharedStorageHandle {
  _PreflightAccess(this.root, this.secrets);
  @override
  final Directory root;
  @override
  final SecretStore secrets;
  bool released = false;
  bool protected = true;
  bool ready = true;
  bool expectedReady = false;
  bool denyLease = false;
  @override
  bool get nativeReady => ready;
  @override
  Future<SharedStorageHandle> acquire({required bool requireReady}) async {
    expect(requireReady, expectedReady);
    if (denyLease) {
      throw CanonicalRelocationFailure(DiagnosticReason.leaseUnavailable);
    }
    return this;
  }

  @override
  Future<void> verifyProtection() async {
    if (!protected) {
      throw CanonicalRelocationFailure(
        DiagnosticReason.protectionClassMismatch,
      );
    }
  }

  @override
  Future<void> release() async {
    released = true;
  }
}

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory sandbox;
  late Directory source;
  late Directory target;
  late _Secrets secrets;
  late String key;
  late DiagnosticContext diagnostic;
  final diagnosticLines = <String>[];
  Directory? vfsCode;
  setUpAll(() async => vfsCode = await SqlcipherFaultVfs.compile());
  tearDownAll(() async => vfsCode?.delete(recursive: true));

  Database open(Directory root, {String? overrideKey}) {
    final db = sqlite3.open(
      '${root.path}/${CanonicalDatabase.relativePath}',
      mode: OpenMode.readWrite,
    );
    try {
      CanonicalDatabase.configure(db, overrideKey ?? key);
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  CanonicalStorageMigration owner(Directory root) => CanonicalStorageMigration(
    diagnosticContext: diagnostic,
    root: root,
    key: key,
    secrets: secrets,
    historicalRoots: const [],
  );

  Future<void> prepare({bool legacy = false}) async {
    if (legacy) await Legacy3143Fixture(source).create();
    final storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => source,
    );
    try {
      await storage.init();
      await storage.getSettings().put(
        'peerlink.notification_text_preview.v1',
        true,
      );
      final group = CanonicalGroupKeyStore(
        '${source.path}/${CanonicalDatabase.relativePath}',
        secrets.values[CanonicalDatabase.keyName]!,
      );
      await group.write({
        '${CanonicalGroupKeyStore.keyPrefix}g': base64Encode(
          List.filled(32, 1),
        ),
        '${CanonicalGroupKeyStore.versionPrefix}g': 1,
      }, null);
      await group.write({
        '${CanonicalGroupKeyStore.keyPrefix}g': base64Encode(
          List.filled(32, 2),
        ),
        '${CanonicalGroupKeyStore.versionPrefix}g': 2,
      }, null);
    } finally {
      await storage.dispose();
    }
    key = secrets.values[CanonicalDatabase.keyName]!;
    // Existing mutation lease is rooted at source until relocation completes.
    await ApplicationPersistence.initialize(
      directory: Directory('${source.path}/secure_storage'),
    );
  }

  Future<void> verify(Directory root) async {
    owner(root).requireComplete();
    await CanonicalGroupKeyStore(
      '${root.path}/${CanonicalDatabase.relativePath}',
      key,
    ).requireComplete();
    final db = open(root);
    try {
      expect(db.select('PRAGMA integrity_check').single.values.first, 'ok');
      expect(db.select('PRAGMA cipher_integrity_check'), isEmpty);
      expect(db.select('PRAGMA foreign_key_check'), isEmpty);
      for (final row in db.select('SELECT id,size,digest FROM media_objects')) {
        final id = row['id'] as String;
        final digest = await EncryptedMediaFormat.decrypt(
          source: '${root.path}/media/objects/${id.substring(0, 2)}/$id.plm',
          objectId: id,
          key: base64Decode(secrets.values[CanonicalMediaStore.keyName]!),
          nativeCrypto: false,
          expectedSize: row['size'] as int,
        );
        expect(digest, row['digest']);
      }
    } finally {
      db.close();
    }
  }

  Map<String, List<String>> domainSnapshot(Directory root) {
    final db = open(root);
    try {
      return {
        for (final table in [
          'chat_messages',
          'chat_summaries',
          'group_key_current',
          'group_key_history',
          'application_state_nodes',
          'media_objects',
          'media_references',
        ])
          table:
              db
                  .select('SELECT * FROM $table')
                  .map((row) => jsonEncode(row.values.toList()))
                  .toList()
                ..sort(),
      };
    } finally {
      db.close();
    }
  }

  Future<void> relocate({
    String? failAt,
    Future<void> Function(Directory)? validation,
  }) => owner(source).relocateToSharedRoot(
    destination: target,
    prepareProtectedDestination: (_) async {},
    verifyDestination: validation ?? verify,
    checkpoint: (phase) async {
      if (phase == failAt) throw StateError('Injected crash');
    },
  );

  Future<void> assertPreserved() async {
    await verify(target);
    expect(
      await File('${source.path}/${CanonicalDatabase.relativePath}').exists(),
      false,
    );
    expect(
      await File(
        '${target.path}/${CanonicalSharedRelocation.sharedReadyPath}',
      ).readAsString(),
      'complete',
    );
    final history = CanonicalGroupKeyStore(
      '${target.path}/${CanonicalDatabase.relativePath}',
      key,
    );
    expect(await history.readVersion('g', 1), base64Encode(List.filled(32, 1)));
    expect(await history.readVersion('g', 2), base64Encode(List.filled(32, 2)));
    final application = CanonicalApplicationState();
    await application.openCanonical(
      legacyDirectory: Directory('${target.path}/secure_storage'),
      databasePath: '${target.path}/${CanonicalDatabase.relativePath}',
      encryptionKey: key,
      foreground: false,
    );
    expect(
      jsonDecode(
        (await application.readBox('peerlink.settings'))!,
      )['peerlink.notification_text_preview.v1'],
      true,
    );
    application.close();
  }

  setUp(() async {
    diagnosticLines.clear();
    diagnostic = DiagnosticLogger(
      console: (_) {},
      file: diagnosticLines.add,
      enabled: (_) => true,
    ).context();
    sandbox = Directory(
      (await Directory.systemTemp.createTemp(
        'shared-relocation-',
      )).resolveSymbolicLinksSync(),
    );
    source = await Directory('${sandbox.path}/private').create();
    target = await Directory('${sandbox.path}/shared').create();
    secrets = _Secrets();
  });
  tearDown(() async {
    ApplicationPersistence.resetForTesting();
    await sandbox.delete(recursive: true);
  });

  for (final scenario in [
    'empty_relays',
    'lease',
    'wal',
    'blob_budget',
    'text_blob_budget',
    'cancel',
  ]) {
    test('production catch-up existing admission: $scenario', () async {
      await prepare();
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      await relocate();
      final access = _PreflightAccess(target, secrets)..expectedReady = true;
      access.denyLease = scenario == 'lease';
      final keys = Map.of(secrets.values);
      final before = domainSnapshot(target);
      if (scenario == 'wal') {
        File(
          '${target.path}/${CanonicalDatabase.relativePath}-wal',
        ).writeAsStringSync('PRIVATE_CANARY');
      }
      final cancellation = InboundCancellation();
      if (scenario == 'cancel') cancellation.cancel();
      var bound = false;
      diagnosticLines.clear();
      var temporaryPreparations = 0;
      final temporary = await sandbox.createTemp('nse-media-');
      final result = await runNseProductionCatchup(
        access: access,
        execution: InboundExecution(
          diagnostic: diagnostic,
          deadline: DateTime.now().add(const Duration(seconds: 18)),
          cancellation: cancellation,
          limits: InboundLimits(
            maxBlobBytes: scenario == 'blob_budget'
                ? 1
                : scenario == 'text_blob_budget'
                ? 64 * 1024
                : 0,
          ),
        ),
        notify: (_) async =>
            fail('No notification without a committed message'),
        bindLog: (_) async {
          bound = true;
        },
        unbindLog: (_) async {
          expect(access.released, false);
          bound = false;
        },
        prepareMediaTemporary: () async {
          temporaryPreparations++;
          return temporary;
        },
      );
      expect(temporaryPreparations, scenario == 'text_blob_budget' ? 1 : 0);
      expect(await temporary.list().isEmpty, isTrue);
      expect(result.reason, switch (scenario) {
        'lease' => DiagnosticReason.leaseUnavailable,
        'wal' => DiagnosticReason.integrityFailure,
        'blob_budget' => DiagnosticReason.invalidConfiguration,
        'cancel' => DiagnosticReason.cancelled,
        _ => DiagnosticReason.relayUnavailable,
      });
      expect(bound, false);
      expect(
        access.released,
        !['blob_budget', 'cancel', 'lease'].contains(scenario),
      );
      expect(secrets.values, keys);
      expect(domainSnapshot(target), before);
      final records = diagnosticLines
          .where((line) => line.startsWith('{'))
          .map(jsonDecode)
          .whereType<Map>()
          .toList();
      expect(records, isNotEmpty);
      expect(
        records.every(
          (r) =>
              r['operation_id'] == diagnostic.operationId &&
              r['run_id'] == diagnostic.runId &&
              r['process_role'] == 'nse',
        ),
        true,
      );
      for (final secret in [target.path, key, 'PRIVATE_CANARY']) {
        expect(diagnosticLines.join(), isNot(contains(secret)));
      }
    });
  }

  for (final scenario in [
    'live_wal',
    'uncommitted_writer',
    'canonical',
    'relocation',
    'group',
    'cleanup',
    'wrong_key',
    'journal',
    'stage',
    'wal_link',
    'db_link',
    'cancel',
    'snapshot_consistency',
    'foreign_key',
  ]) {
    test('runtime SH snapshot admission: $scenario', () async {
      await prepare();
      await relocate();
      final writer = open(target);
      addTearDown(writer.close);
      writer.execute('PRAGMA journal_mode=WAL');
      writer.execute('PRAGMA wal_autocheckpoint=0');
      writer.execute('CREATE TABLE admission_canary(value INTEGER)');
      writer.execute('INSERT INTO admission_canary VALUES(1)');
      final path = '${target.path}/${CanonicalDatabase.relativePath}';
      expect(File('$path-wal').lengthSync(), greaterThan(32));
      // Immutable operator proof must still reject this same healthy live store.
      expect(
        () => owner(target).attestSharedComplete(),
        throwsA(isA<DiagnosticException>()),
      );
      switch (scenario) {
        case 'uncommitted_writer':
          writer.execute('BEGIN IMMEDIATE');
          writer.execute('UPDATE admission_canary SET value=2');
        case 'canonical':
          writer.execute(
            "UPDATE canonical_storage_migration SET phase='legacy_cleanup'",
          );
        case 'relocation':
          writer.execute(
            "UPDATE canonical_shared_relocation SET phase='copying'",
          );
        case 'group':
          writer.execute("UPDATE group_key_promotion SET phase='staging'");
        case 'cleanup':
          writer.execute(
            "INSERT INTO canonical_storage_sources(source,kind,digest,cleaned) VALUES('PRIVATE_CANARY','unknown','',0)",
          );
        case 'foreign_key':
          writer.execute('PRAGMA foreign_keys=OFF');
          writer.execute('UPDATE group_key_current SET key_version=999');
        case 'journal' || 'stage':
          File(
            '$path${scenario == 'journal' ? '-journal' : '.stage'}',
          ).writeAsStringSync('PRIVATE_CANARY');
        case 'wal_link':
          // Use a second synthetic root so the active writer's inode is untouched.
          final linkedRoot = await sandbox.createTemp('linked-wal-');
          await Directory('${linkedRoot.path}/database').create();
          await Directory('${linkedRoot.path}/migration').create();
          await File(
            path,
          ).copy('${linkedRoot.path}/${CanonicalDatabase.relativePath}');
          await File(
            '${target.path}/${CanonicalDatabase.readinessMarker}',
          ).copy('${linkedRoot.path}/${CanonicalDatabase.readinessMarker}');
          Link(
            '${linkedRoot.path}/${CanonicalDatabase.relativePath}-wal',
          ).createSync('$path-wal');
          expect(
            () => CanonicalDatabase.requireLiveAdmissionFiles(
              linkedRoot,
              maxBytes: CanonicalStorageMigration.evidenceLimit,
            ),
            throwsA(
              isA<DiagnosticFailure>().having(
                (e) => e.diagnosticReason,
                'reason',
                DiagnosticReason.invalidCanonicalRoot,
              ),
            ),
          );
          return;
        case 'db_link':
          final linkedRoot = await sandbox.createTemp('linked-db-');
          await Directory('${linkedRoot.path}/database').create();
          Link(
            '${linkedRoot.path}/${CanonicalDatabase.relativePath}',
          ).createSync(path);
          expect(
            () => CanonicalDatabase.requireLiveAdmissionFiles(
              linkedRoot,
              maxBytes: CanonicalStorageMigration.evidenceLimit,
            ),
            throwsA(
              isA<DiagnosticFailure>().having(
                (e) => e.diagnosticReason,
                'reason',
                DiagnosticReason.invalidCanonicalRoot,
              ),
            ),
          );
          return;
      }
      final admission = CanonicalStorageMigration(
        root: target,
        key: scenario == 'wrong_key' ? '3' * 64 : key,
        secrets: secrets,
        historicalRoots: const [],
        diagnosticContext: diagnostic,
      );
      final before = File(path).readAsBytesSync();
      final walBefore = File('$path-wal').readAsBytesSync();
      diagnosticLines.clear();
      void run() => admission.admitSharedComplete(
        onCheckpoint: (checkpoint) {
          if (scenario == 'cancel' &&
              checkpoint == DiagnosticCheckpoint.sharedAdmissionSnapshot) {
            throw CanonicalRelocationFailure(DiagnosticReason.nseExpiration);
          }
          if (scenario == 'snapshot_consistency' &&
              checkpoint == DiagnosticCheckpoint.attestationMigration) {
            writer.execute(
              "UPDATE canonical_storage_migration SET phase='legacy_cleanup'",
            );
          }
        },
      );
      if ([
        'live_wal',
        'uncommitted_writer',
        'snapshot_consistency',
      ].contains(scenario)) {
        run();
      } else {
        expect(
          run,
          throwsA(
            isA<DiagnosticFailure>().having(
              (e) => e.diagnosticReason,
              'reason',
              scenario == 'wrong_key'
                  ? DiagnosticReason.authenticationFailure
                  : scenario == 'foreign_key'
                  ? DiagnosticReason.integrityFailure
                  : scenario == 'cancel'
                  ? DiagnosticReason.nseExpiration
                  : DiagnosticReason.migrationDeferred,
            ),
          ),
        );
      }
      expect(File(path).readAsBytesSync(), before);
      if (scenario != 'snapshot_consistency') {
        expect(File('$path-wal').readAsBytesSync(), walBefore);
      }
      if (scenario == 'uncommitted_writer') writer.execute('ROLLBACK');
      final records = diagnosticLines.map(jsonDecode).whereType<Map>().toList();
      expect(records, isNotEmpty);
      expect(
        records.every(
          (r) =>
              r['operation_id'] == diagnostic.operationId &&
              r['run_id'] == diagnostic.runId,
        ),
        true,
      );
      expect(
        records.any((r) => r['checkpoint'] == 'shared_admission_files'),
        true,
      );
      for (final secret in [target.path, key, 'PRIVATE_CANARY']) {
        expect(diagnosticLines.join(), isNot(contains(secret)));
      }
    });
  }

  test(
    'SH snapshot is query-only and observes committed WAL without checkpoint',
    () async {
      await prepare();
      await relocate();
      final writer = open(target);
      addTearDown(writer.close);
      writer.execute('PRAGMA journal_mode=WAL');
      writer.execute('PRAGMA wal_autocheckpoint=0');
      writer.execute('CREATE TABLE admission_canary(value INTEGER)');
      writer.execute('INSERT INTO admission_canary VALUES(1)');
      final snapshot = CanonicalDatabase.openForLiveAdmission(
        root: target,
        key: key,
        maxBytes: CanonicalStorageMigration.evidenceLimit,
      );
      try {
        expect(
          snapshot.select('SELECT value FROM admission_canary').single['value'],
          1,
        );
        writer.execute('INSERT INTO admission_canary VALUES(2)');
        expect(
          snapshot
              .select('SELECT COUNT(*) n FROM admission_canary')
              .single['n'],
          1,
        );
        expect(
          () => snapshot.execute('DELETE FROM admission_canary'),
          throwsA(isA<SqliteException>()),
        );
        expect(
          writer.select('SELECT COUNT(*) n FROM admission_canary').single['n'],
          2,
        );
      } finally {
        snapshot.close();
      }
      owner(target).admitSharedComplete();
    },
  );

  for (final scenario in [
    'complete',
    'canonical',
    'relocation',
    'group',
    'cleanup',
    'foreign_key',
    'wal',
    'shm',
    'wrong_key',
    'missing_key',
    'native_ready',
    'protection',
    'lease',
    'log_bind',
    'log_unbind',
  ]) {
    test('Stage 3 immutable preflight: $scenario', () async {
      await prepare();
      await relocate();
      for (final name in SharedSecretPromotion.profileKeys) {
        secrets.values.putIfAbsent(name, () => 'PRIVATE_CANARY');
      }
      final access = _PreflightAccess(target, secrets)..expectedReady = true;
      if (const [
        'canonical',
        'relocation',
        'group',
        'cleanup',
        'foreign_key',
      ].contains(scenario)) {
        final db = open(target);
        try {
          switch (scenario) {
            case 'canonical':
              db.execute(
                "UPDATE canonical_storage_migration SET phase='legacy_cleanup'",
              );
            case 'relocation':
              db.execute(
                "UPDATE canonical_shared_relocation SET phase='copying'",
              );
            case 'group':
              db.execute("UPDATE group_key_promotion SET phase='staging'");
            case 'cleanup':
              db.execute(
                "UPDATE canonical_storage_sources SET cleaned=0,kind='unknown'",
              );
              if (db.updatedRows == 0) {
                db.execute(
                  "INSERT INTO canonical_storage_sources(source,kind,digest,cleaned) VALUES('PRIVATE_CANARY','unknown','',0)",
                );
              }
            case 'foreign_key':
              db.execute('PRAGMA foreign_keys=OFF');
              db.execute('UPDATE group_key_current SET key_version=999');
          }
        } finally {
          db.close();
        }
      }
      if (scenario == 'wal' || scenario == 'shm') {
        File(
          '${target.path}/${CanonicalDatabase.relativePath}-$scenario',
        ).writeAsStringSync('PRIVATE_CANARY');
      }
      if (scenario == 'wrong_key') {
        secrets.values[CanonicalDatabase.keyName] = '3' * 64;
      }
      if (scenario == 'missing_key') {
        secrets.values.remove(CanonicalDatabase.keyName);
      }
      if (scenario == 'native_ready') access.ready = false;
      if (scenario == 'protection') access.protected = false;
      if (scenario == 'lease') access.denyLease = true;
      Map<String, List<int>> bytes() => {
        for (final file in target.listSync(recursive: true).whereType<File>())
          file.path: file.readAsBytesSync(),
      };
      final before = bytes();
      final keys = Map.of(secrets.values);
      diagnosticLines.clear();
      var bindAttempts = 0;
      final report = await inspectIosNseStage3(
        access: access,
        context: diagnostic,
        bindLog: (_) async {
          bindAttempts++;
          if (scenario == 'log_bind') {
            throw CanonicalRelocationFailure(DiagnosticReason.writeFailure);
          }
        },
        unbindLog: (_) async {
          if (scenario == 'log_unbind') {
            throw CanonicalRelocationFailure(DiagnosticReason.writeFailure);
          }
        },
      );
      expect(report['status'], scenario == 'complete' ? 'PASS' : 'FAIL');
      expect(report['callback'], 'NOT_RUN');
      expect(report['catchup'], 'OFF');
      expect(access.released, scenario != 'lease');
      expect(
        bindAttempts,
        const ['protection', 'lease'].contains(scenario) ? 0 : 1,
      );
      expect(bytes(), before);
      expect(secrets.values, keys);
      final safe = '${jsonEncode(report)}${diagnosticLines.join()}';
      for (final private in [target.path, key, 'PRIVATE_CANARY']) {
        expect(safe, isNot(contains(private)));
      }
      final records = diagnosticLines.map(jsonDecode).whereType<Map>().toList();
      final expectedCheckpoint = switch (scenario) {
        'complete' || 'log_unbind' => 'attestationCleanup',
        'canonical' => 'attestationMigration',
        'relocation' => 'attestationRelocation',
        'group' => 'attestationGroup',
        'cleanup' => 'attestationCleanup',
        'foreign_key' => 'attestationForeignKeys',
        'wal' || 'shm' => 'attestationSidecars',
        'wrong_key' => 'attestationIntegrity',
        _ => null,
      };
      expect(report['attestation_checkpoint'], expectedCheckpoint);
      final checkpoints = records
          .where((r) => r.containsKey('checkpoint'))
          .toList();
      if (expectedCheckpoint != null) {
        expect(checkpoints, isNotEmpty);
        final terminal = checkpoints.last;
        expect(terminal['event_code'], 'STORAGE_INTEGRITY');
        expect(
          terminal['result'],
          const ['complete', 'log_unbind'].contains(scenario)
              ? 'success'
              : (const ['wrong_key', 'foreign_key'].contains(scenario)
                    ? 'failed'
                    : 'deferred'),
        );
        expect(
          checkpoints.map((r) => r['checkpoint']).toSet().length,
          const ['complete', 'log_unbind', 'cleanup'].contains(scenario)
              ? 7
              : const ['canonical'].contains(scenario)
              ? 4
              : scenario == 'relocation'
              ? 5
              : scenario == 'group'
              ? 6
              : scenario == 'foreign_key'
              ? 3
              : scenario == 'wrong_key'
              ? 2
              : 1,
        );
      } else {
        expect(checkpoints, isEmpty);
      }
      expect(records, isNotEmpty);
      expect(records.map((r) => r['operation_id']).toSet(), {
        diagnostic.operationId,
      });
      expect(records.map((r) => r['run_id']).toSet(), {diagnostic.runId});
      if (scenario != 'complete') {
        expect(
          records.any(
            (r) => r['result'] == 'failed' || r['result'] == 'deferred',
          ),
          true,
        );
      }
      if (scenario == 'wal' || scenario == 'shm') {
        expect(report['reason_code'], DiagnosticReason.migrationDeferred.name);
      }
      if (scenario == 'lease') {
        expect(report['reason_code'], DiagnosticReason.leaseUnavailable.name);
      }
    });
  }

  for (final scenario in [
    'success',
    'wal',
    'wrong_key',
    'missing_key',
    'lease',
    'protection',
    'ready',
    'cancel_before',
    'cancel_after',
    'bind',
    'unbind',
  ]) {
    test('NSE admission-only preserves domain state: $scenario', () async {
      await prepare();
      await relocate();
      for (final name in SharedSecretPromotion.profileKeys) {
        secrets.values.putIfAbsent(name, () => 'PRIVATE_CANARY');
      }
      final access = _PreflightAccess(target, secrets)..expectedReady = true;
      if (scenario == 'wal') {
        File(
          '${target.path}/${CanonicalDatabase.relativePath}-wal',
        ).writeAsStringSync('PRIVATE_CANARY');
      }
      if (scenario == 'wrong_key') {
        secrets.values[CanonicalDatabase.keyName] = '3' * 64;
      }
      if (scenario == 'missing_key') {
        secrets.values.remove(CanonicalDatabase.keyName);
      }
      access.denyLease = scenario == 'lease';
      access.protected = scenario != 'protection';
      access.ready = scenario != 'ready';
      Map<String, List<int>> snapshot() => {
        for (final f in target.listSync(recursive: true).whereType<File>())
          f.path: f.readAsBytesSync(),
      };
      final before = snapshot();
      final keys = Map.of(secrets.values);
      var checks = 0;
      var admitted = 0;
      diagnosticLines.clear();
      final result = await runNseProductionAdmission(
        access: access,
        context: diagnostic.forProcess(DiagnosticProcessRole.nse),
        check: () {
          checks++;
          if (scenario == 'cancel_before' ||
              scenario == 'cancel_after' && checks == 2) {
            throw CanonicalRelocationFailure(DiagnosticReason.nseExpiration);
          }
        },
        bindLog: (_) async {
          if (scenario == 'bind') {
            throw CanonicalRelocationFailure(DiagnosticReason.writeFailure);
          }
        },
        unbindLog: (_) async {
          if (scenario == 'unbind') {
            throw CanonicalRelocationFailure(DiagnosticReason.writeFailure);
          }
        },
        runAdmitted: (handle) async {
          expect(handle, same(access));
          expect(access.released, false);
          admitted++;
        },
      );
      final expected = switch (scenario) {
        'success' => DiagnosticReason.none,
        'wal' => DiagnosticReason.migrationDeferred,
        'wrong_key' => DiagnosticReason.authenticationFailure,
        'missing_key' => DiagnosticReason.keychainUnavailable,
        'lease' => DiagnosticReason.leaseUnavailable,
        'protection' => DiagnosticReason.protectionClassMismatch,
        'ready' => DiagnosticReason.nativeReadinessMissing,
        'cancel_before' || 'cancel_after' => DiagnosticReason.nseExpiration,
        _ => DiagnosticReason.writeFailure,
      };
      expect(result.reason, expected);
      expect(admitted, const ['success', 'unbind'].contains(scenario) ? 1 : 0);
      expect(result.passed, scenario == 'success');
      expect(
        access.released,
        !const ['cancel_before', 'lease'].contains(scenario),
      );
      expect(snapshot(), before);
      expect(secrets.values, keys);
      final records = diagnosticLines.map(jsonDecode).whereType<Map>().toList();
      expect(
        records.every(
          (r) =>
              r['process_role'] == 'nse' &&
              r['operation_id'] == diagnostic.operationId &&
              r['run_id'] == diagnostic.runId,
        ),
        true,
      );
      expect(
        records.any((r) => r['event_code'] == 'NSE_STORAGE_READY'),
        const ['success', 'unbind'].contains(scenario),
      );
      final safe = diagnosticLines.join();
      for (final private in [target.path, key, 'PRIVATE_CANARY']) {
        expect(safe, isNot(contains(private)));
      }
      for (final forbidden in [
        'RELAY_FETCH',
        'RELAY_ACK',
        'CHAT_DURABLE_COMMIT',
      ]) {
        expect(safe, isNot(contains(forbidden)));
      }
    });
  }

  test('fresh completed canonical profile and N+1 shared relocation', () async {
    await prepare();
    final identityBefore = Map.of(secrets.values);
    await relocate();
    await assertPreserved();
    await relocate();
    await assertPreserved();
    expect(secrets.values, identityBefore);
  });

  test(
    'private diagnostic files stay with logger across relocation and replay',
    () async {
      await prepare(legacy: true);
      final files = <File>[];
      for (final name in ['app-v2.log', 'app-v2_1.log']) {
        final file = File('${source.path}/logs/$name');
        await file.parent.create(recursive: true);
        await file.writeAsString('synthetic protected diagnostic', flush: true);
        files.add(file);
      }
      await expectLater(relocate(failAt: 'database_copied'), throwsStateError);
      await relocate();
      await assertPreserved();
      await relocate();
      for (final file in files) {
        expect(await file.readAsString(), 'synthetic protected diagnostic');
        expect(
          await File(
            '${target.path}/logs/${file.uri.pathSegments.last}',
          ).exists(),
          false,
        );
      }
    },
  );

  test(
    'failed relocation exports last checkpoint and correlated recovery',
    () async {
      await prepare();
      await expectLater(relocate(failAt: 'database_copied'), throwsStateError);
      final failed = diagnosticLines
          .map((line) => jsonDecode(line) as Map)
          .toList();
      expect(
        failed.where((r) => r['checkpoint'] == 'database_copied'),
        hasLength(1),
      );
      expect(failed.last['result'], 'failed');
      expect(failed.any((r) => r['checkpoint'] == 'root_promoted'), false);
      diagnosticLines.clear();
      await relocate();
      final recovery = diagnosticLines
          .map((line) => jsonDecode(line) as Map)
          .toList();
      expect(
        recovery.any((r) => r['event_code'] == 'MIGRATION_RECOVERY'),
        true,
      );
      expect(recovery.any((r) => r['checkpoint'] == 'complete_durable'), true);
      expect(
        recovery.any((r) => r['event_code'] == 'RELOCATION_COMPLETED'),
        true,
      );
      expect(recovery.map((r) => r['operation_id']).toSet(), {
        diagnostic.operationId,
      });
      expect(diagnosticLines.join(), isNot(contains(source.path)));
      expect(diagnosticLines.join(), isNot(contains(key)));
      await assertPreserved();
    },
  );

  // Faults run only on disposable synthetic roots. Checkpoint injection proves
  // recovery at that boundary, not an OS allocation failure inside SQLite.
  for (final phase in [
    'destination_preparation',
    'source_sealed',
    'database_copy_chunk',
    'media_copy_chunk',
    'destination_verified',
    'before_source_cleanup',
    'source_file_removed',
    'source_removed',
  ]) {
    test('ENOSPC at $phase preserves source and resumes', () async {
      await prepare(legacy: true);
      final keysBefore = Map.of(secrets.values);
      final domainBefore = domainSnapshot(source);
      await expectLater(
        owner(source).relocateToSharedRoot(
          destination: target,
          prepareProtectedDestination: (_) async {
            if (phase == 'destination_preparation') {
              throw const FileSystemException(
                'Synthetic disk full',
                '',
                OSError('No space left on device', 28),
              );
            }
          },
          verifyDestination: verify,
          checkpoint: (current) async {
            if (current == phase) {
              throw const FileSystemException(
                'Synthetic disk full',
                '',
                OSError('No space left on device', 28),
              );
            }
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      // After verified promotion cleanup may already have retired source bytes;
      // the authenticated destination must remain intact in that case.
      final authority =
          ['source_file_removed', 'source_removed'].contains(phase)
          ? target
          : source;
      await verify(authority);
      expect(domainSnapshot(authority), domainBefore);
      expect(secrets.values, keysBefore);
      final failure = diagnosticLines
          .map((line) => jsonDecode(line) as Map)
          .lastWhere((event) => event['result'] == 'failed');
      expect(failure['reason_code'], 'storage_full');
      expect(failure['event_code'], 'RELOCATION_STARTED');
      expect(failure['operation_id'], diagnostic.operationId);
      expect(failure['run_id'], isNotEmpty);
      expect(failure['process_role'], 'runner');
      expect(failure['stage'], isNotEmpty);
      expect(diagnosticLines.join(), isNot(contains(source.path)));
      expect(diagnosticLines.join(), isNot(contains(key)));
      expect(
        await File(
          '${target.path}/${CanonicalSharedRelocation.sharedReadyPath}',
        ).exists(),
        false,
      );
      await relocate();
      await assertPreserved();
      expect(domainSnapshot(target), domainBefore);
      await relocate();
      await assertPreserved();
      expect(domainSnapshot(target), domainBefore);
    });
  }

  for (final boundary in [
    ('database_stage', 'open'),
    ('database_stage', 'write'),
    ('database_stage', 'flush'),
    ('database_stage', 'rename'),
    ('media_stage', 'open'),
    ('media_stage', 'write'),
    ('media_stage', 'flush'),
    ('media_stage', 'rename'),
    ('source_database', 'delete'),
    ('source_media', 'delete'),
    ('native_ready', 'write'),
    ('native_ready', 'rename'),
    ('shared_ready', 'write'),
    ('shared_ready', 'rename'),
  ]) {
    for (final osCode in [28, 13]) {
      test('file boundary ${boundary.$1}/${boundary.$2} errno=$osCode '
          'fails closed and recovers twice', () async {
        await prepare(legacy: true);
        final keysBefore = Map.of(secrets.values);
        final domainBefore = domainSnapshot(source);
        final fault = RelocationFileFault(
          (path) => switch (boundary.$1) {
            'database_stage' =>
              path ==
                  '${target.path}/${CanonicalDatabase.relativePath}.relocation',
            'media_stage' =>
              path.startsWith('${target.path}/media/objects/') &&
                  path.endsWith('.plm.relocation'),
            'source_database' =>
              path == '${source.path}/${CanonicalDatabase.relativePath}',
            'source_media' =>
              path.startsWith('${source.path}/media/objects/') &&
                  path.endsWith('.plm'),
            'native_ready' =>
              path ==
                  '${target.path}/'
                      '${CanonicalStorageMigration.nativeReadinessPath}.tmp',
            'shared_ready' =>
              path ==
                  '${target.path}/'
                      '${CanonicalSharedRelocation.sharedReadyPath}.tmp',
            _ => false,
          },
          boundary.$2,
          osCode: osCode,
        );

        await expectLater(
          fault.run(relocate),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.osError?.errorCode,
              'errno',
              osCode,
            ),
          ),
        );
        expect(
          fault.hits,
          1,
          reason: 'The specified file operation was reached',
        );
        expect(secrets.values, keysBefore);
        expect(
          await File(
            '${target.path}/'
            '${CanonicalSharedRelocation.sharedReadyPath}',
          ).exists(),
          false,
        );

        final targetDb = File(
          '${target.path}/${CanonicalDatabase.relativePath}',
        );
        String? phase;
        if (await targetDb.exists()) {
          phase = owner(target).sharedRelocationPhase();
        }
        // The journal may already be durably complete while publication of
        // its derived native certificate fails. Native admission still needs
        // the absent shared-ready marker asserted above; it is repairable.
        if (phase != 'complete') {
          await expectLater(
            () async => owner(target).requireSharedComplete(),
            throwsA(anyOf(isA<StateError>(), isA<SqliteException>())),
          );
        } else {
          owner(target).requireSharedComplete();
        }
        final promoted = phase == 'promoted' || phase == 'complete';
        final authority = promoted ? target : source;
        await verify(authority);
        expect(domainSnapshot(authority), domainBefore);
        if (boundary.$1 == 'database_stage' || boundary.$1 == 'media_stage') {
          expect(phase, isNot(anyOf('promoted', 'complete')));
        }
        final failure = diagnosticLines
            .map((line) => jsonDecode(line) as Map)
            .lastWhere((event) => event['result'] == 'failed');
        expect(
          failure['reason_code'],
          osCode == 28 ? 'storage_full' : 'permission_denied',
        );
        expect(failure['event_code'], 'RELOCATION_STARTED');
        expect(failure['operation_id'], isNotEmpty);
        expect(diagnosticLines.join(), isNot(contains(source.path)));
        expect(diagnosticLines.join(), isNot(contains(target.path)));
        expect(diagnosticLines.join(), isNot(contains(key)));
        final operationId = failure['operation_id'];

        for (var restart = 0; restart < 2; restart++) {
          await relocate();
          await assertPreserved();
          owner(target).requireSharedComplete();
          expect(domainSnapshot(target), domainBefore);
          expect(secrets.values, keysBefore);
        }
        final recovery = diagnosticLines
            .map((line) => jsonDecode(line) as Map)
            .where((event) => event['event_code'] == 'MIGRATION_RECOVERY');
        expect(recovery, isNotEmpty);
        expect(
          recovery.every((event) => event['operation_id'] == operationId),
          true,
        );
      });
    }
  }

  for (final scenario in [
    (
      name: 'source journal WAL append',
      root: 'source',
      phase: '',
      kind: 2,
      method: 2,
      code: 13,
    ),
    (
      name: 'source journal WAL sync',
      root: 'source',
      phase: '',
      kind: 2,
      method: 3,
      code: 1034,
    ),
    (
      name: 'source checkpoint database write',
      root: 'source',
      phase: '',
      kind: 1,
      method: 2,
      code: 778,
    ),
    (
      name: 'source checkpoint database sync',
      root: 'source',
      phase: '',
      kind: 1,
      method: 3,
      code: 1034,
    ),
    (
      name: 'destination promotion WAL append',
      root: 'target',
      phase: 'destination_verified',
      kind: 2,
      method: 2,
      code: 13,
    ),
    (
      name: 'destination promotion WAL sync',
      root: 'target',
      phase: 'destination_verified',
      kind: 2,
      method: 3,
      code: 1034,
    ),
    (
      name: 'destination promotion checkpoint write',
      root: 'target',
      phase: 'destination_verified',
      kind: 1,
      method: 2,
      code: 778,
    ),
    (
      name: 'destination completion WAL append',
      root: 'target',
      phase: 'source_removed',
      kind: 2,
      method: 2,
      code: 13,
    ),
    (
      name: 'destination completion WAL sync',
      root: 'target',
      phase: 'source_removed',
      kind: 2,
      method: 3,
      code: 1034,
    ),
  ]) {
    test('native VFS ${scenario.name} fails closed and owner replays', () async {
      await prepare(legacy: true);
      final before = domainSnapshot(source);
      final keys = Map<String, String>.of(secrets.values);
      final path =
          '${(scenario.root == 'source' ? source : target).path}/${CanonicalDatabase.relativePath}';
      final vfs = SqlcipherFaultVfs.install(vfsCode!, path);
      void arm() => vfs.arm(
        kind: scenario.kind,
        method: scenario.method,
        code: scenario.code,
      );
      try {
        Object? caught;
        try {
          await owner(source).relocateToSharedRoot(
            destination: target,
            prepareProtectedDestination: (_) async {
              if (scenario.phase.isEmpty) arm();
            },
            verifyDestination: verify,
            checkpoint: (phase) async {
              if (phase == scenario.phase) arm();
            },
          );
        } catch (error) {
          caught = error;
        }
        expect(vfs.hits, 1, reason: scenario.name);
        expect(caught, isA<SqliteException>());
        final error = caught! as SqliteException;
        expect(error.extendedResultCode, scenario.code);
        expect(
          classifyDiagnosticError(error),
          scenario.code == 13
              ? DiagnosticReason.storageFull
              : DiagnosticReason.databaseFailure,
        );
        vfs.disarm();
        expect(
          File(
            '${target.path}/${CanonicalSharedRelocation.sharedReadyPath}',
          ).existsSync(),
          false,
        );
        expect(secrets.values, keys);
        final authority = scenario.phase == 'source_removed' ? target : source;
        await verify(authority);
        expect(domainSnapshot(authority), before);
        final failed = diagnosticLines
            .map((line) => jsonDecode(line) as Map)
            .where((event) => event['result'] == 'failed')
            .last;
        expect(
          failed['reason_code'],
          scenario.code == 13 ? 'storage_full' : 'database_failure',
        );
        expect(failed['operation_id'], isNotEmpty);
        expect(diagnosticLines.join(), isNot(contains(key)));
        expect(diagnosticLines.join(), isNot(contains(source.path)));
        for (var restart = 0; restart < 2; restart++) {
          await relocate();
          await assertPreserved();
          expect(domainSnapshot(target), before);
          expect(secrets.values, keys);
        }
      } finally {
        vfs.disarm();
        vfs.dispose();
      }
    });
  }

  test(
    'source-derived 3.14.3 migrates once then relocates SQLCipher and PLM1',
    () async {
      await prepare(legacy: true);
      final before = open(source);
      final messages = before
          .select('SELECT count(*) n FROM chat_messages')
          .single['n'];
      before.close();
      await relocate();
      await assertPreserved();
      final after = open(target);
      expect(
        after.select('SELECT count(*) n FROM chat_messages').single['n'],
        messages,
      );
      after.close();
    },
  );

  for (final phase in [
    'source_sealed',
    'database_copy_chunk',
    'database_copied',
    'media_copy_chunk',
    'media_transferred',
    'destination_verified',
    'promoted',
    'before_source_cleanup',
    'source_file_removed',
    'source_removed',
    'complete',
    'shared_ready',
  ]) {
    test(
      'interruption at $phase recovers without losing source or history',
      () async {
        await prepare(legacy: true);
        await expectLater(relocate(failAt: phase), throwsStateError);
        await relocate();
        await assertPreserved();
      },
    );
  }

  test('wrong SQLCipher key denies without source cleanup', () async {
    await prepare();
    key = '0' * 64;
    await expectLater(relocate(), throwsStateError);
    expect(
      await File('${source.path}/${CanonicalDatabase.relativePath}').exists(),
      true,
    );
  });

  test('symlink and overlapping roots deny before bytes are copied', () async {
    await prepare();
    final actual = target;
    final link = await Link('${sandbox.path}/link').create(actual.path);
    target = Directory(link.path);
    await expectLater(relocate(), throwsStateError);
    target = source;
    await expectLater(relocate(), throwsStateError);
    expect(await actual.list().isEmpty, true);
  });

  test('unknown private residue blocks without deleting unique data', () async {
    await prepare();
    await File('${source.path}/unexpected').writeAsString('unique');
    await expectLater(relocate(), throwsStateError);
    expect(await File('${source.path}/unexpected').readAsString(), 'unique');
    final failure = jsonDecode(diagnosticLines.last) as Map;
    expect(failure['result'], 'failed');
    expect(failure['reason_code'], 'foreign_storage_file');
    expect(failure['operation_id'], isNotEmpty);
    expect(diagnosticLines.join(), isNot(contains(source.path)));
  });

  for (final name in ['source-0.sqlite', 'source-6.sqlite']) {
    test(
      'completed source with retained recovery $name denies relocation',
      () async {
        await prepare();
        owner(source).requireComplete();
        final before = domainSnapshot(source);
        final identity = Map.of(secrets.values);
        final snapshot = File('${source.path}/database/recovery/$name');
        await snapshot.parent.create(recursive: true);
        // Use a real encrypted DB copy: no malformed-file shortcut is involved.
        await File(
          '${source.path}/${CanonicalDatabase.relativePath}',
        ).copy(snapshot.path);
        final bytes = await snapshot.readAsBytes();
        await owner(source).publishNativeReadiness();

        await expectLater(
          relocate(),
          throwsA(
            isA<CanonicalRelocationFailure>().having(
              (failure) => failure.diagnosticReason,
              'reason',
              DiagnosticReason.foreignStorageFile,
            ),
          ),
        );

        expect(await snapshot.readAsBytes(), bytes);
        expect(domainSnapshot(source), before);
        expect(secrets.values, identity);
        expect(
          await File(
            '${source.path}/${CanonicalStorageMigration.nativeReadinessPath}',
          ).exists(),
          false,
        );
        expect(
          await File(
            '${target.path}/${CanonicalDatabase.relativePath}',
          ).exists(),
          false,
        );
        final failure = jsonDecode(diagnosticLines.last) as Map;
        expect(failure['reason_code'], 'foreign_storage_file');
        expect(failure['result'], 'failed');
        expect(failure['operation_id'], isNotEmpty);
        expect(diagnosticLines.join(), isNot(contains(source.path)));
        expect(diagnosticLines.join(), isNot(contains(name)));
      },
    );
  }

  test(
    'invalid source manifest fails with classified integrity reason',
    () async {
      await prepare();
      final database = open(source);
      try {
        database.execute(
          'CREATE TABLE canonical_shared_relocation '
          '(id INTEGER PRIMARY KEY, phase TEXT NOT NULL, manifest TEXT NOT NULL)',
        );
        database.execute(
          "INSERT INTO canonical_shared_relocation VALUES(1,'invalid','{}')",
        );
      } finally {
        database.close();
      }
      await expectLater(relocate(), throwsA(isA<CanonicalRelocationFailure>()));
      expect(
        (jsonDecode(diagnosticLines.last) as Map)['reason_code'],
        'integrity_mismatch',
      );
      expect(
        await File('${source.path}/${CanonicalDatabase.relativePath}').exists(),
        true,
      );
      expect(
        await File('${target.path}/${CanonicalDatabase.relativePath}').exists(),
        false,
      );
    },
  );

  test('unknown diagnostic filename is not adopted as logger output', () async {
    await prepare();
    final file = File('${source.path}/logs/private.log');
    await file.parent.create(recursive: true);
    await file.writeAsString('unique');
    await expectLater(relocate(), throwsStateError);
    expect(await file.readAsString(), 'unique');
    expect(
      (jsonDecode(diagnosticLines.last) as Map)['reason_code'],
      'foreign_storage_file',
    );
  });

  test(
    'destination authentication failure keeps the only source and readiness closed',
    () async {
      await prepare();
      await expectLater(
        relocate(validation: (_) async => throw StateError('PLM1 unavailable')),
        throwsStateError,
      );
      expect(
        await File('${source.path}/${CanonicalDatabase.relativePath}').exists(),
        true,
      );
      expect(
        await File(
          '${target.path}/${CanonicalSharedRelocation.sharedReadyPath}',
        ).exists(),
        false,
      );
    },
  );
}
