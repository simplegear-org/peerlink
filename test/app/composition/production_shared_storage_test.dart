// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/composition/shared_storage_composition.dart';
import 'package:peerlink/app/composition/app_composition_root.dart';
import 'package:peerlink/core/platform/shared_storage_access.dart';
import 'package:peerlink/core/platform/ios_shared_storage_access.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/storage_migration_progress.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:sqlite3/sqlite3.dart';
import '../../fixtures/storage_3143/legacy_fixture.dart';
import '../../support/relocation_file_fault.dart';
import '../../support/sqlcipher_fault_vfs.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  bool denied = false;
  bool denyLegacyGroupAliases = false;
  int? failWriteAt;
  int writes = 0;
  @override
  Future<String?> read(String key) async {
    if (denied) throw StateError('Protected state denied');
    if (denyLegacyGroupAliases && key.contains('group_key')) {
      throw StateError('Legacy group alias denied by native capability');
    }
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (writes++ == failWriteAt) throw StateError('Interrupted promotion');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _Access implements SharedStorageAccess, SharedStorageHandle {
  _Access(this.root);
  @override
  final Directory root;
  @override
  final _Secrets secrets = _Secrets();
  bool held = false;
  bool protection = true;
  @override
  bool get nativeReady => File(
    '${root.path}/${CanonicalSharedRelocation.sharedReadyPath}',
  ).existsSync();
  @override
  Future<SharedStorageHandle> acquire({required bool requireReady}) async {
    if (held || requireReady && !nativeReady) {
      throw StateError('Lease unavailable');
    }
    held = true;
    return this;
  }

  @override
  Future<void> verifyProtection() async {
    if (!protection) throw StateError('Protection unavailable');
  }

  @override
  Future<void> release() async {
    held = false;
  }
}

class _FailedHeadlessStorage extends StorageService {
  bool disposed = false;
  @override
  Future<void> initLightweight() async =>
      throw StateError('Synthetic admission denial');
  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'headless admission failure disposes its leased storage owner',
    () async {
      final failed = _FailedHeadlessStorage();
      await expectLater(
        AppCompositionRoot(
          storageFactory: () => failed,
        ).createHeadlessMessageRuntime(),
        throwsStateError,
      );
      expect(failed.disposed, true);
    },
  );
  late Directory sandbox, source, target;
  late _Secrets secrets;
  late _Access access;
  StorageService? storage;
  final progress = <StorageMigrationProgress>[];
  Directory? vfsCode;
  setUpAll(() async => vfsCode = await SqlcipherFaultVfs.compile());
  tearDownAll(() async => vfsCode?.delete(recursive: true));
  Future<StorageService> open({
    String? failAt,
    String? migrationFailAt,
    bool restricted = false,
  }) => SharedStorageComposition.openForeground(
    access: access,
    privateRoot: source,
    privateSecrets: secrets,
    historicalRoots: const [],
    nativeMediaCrypto: false,
    allowFresh: !restricted,
    allowPrivateRelocation: !restricted,
    capturePreparationFailures: restricted,
    onMigrationProgress: progress.add,
    migrationPhaseObserver: (phase) {
      if (phase == migrationFailAt) throw StateError('Injected stop');
    },
    checkpoint: (phase) async {
      if (phase == failAt) throw StateError('Injected stop');
    },
  );
  Future<StorageService> publication({String? migrationFailAt}) =>
      SharedStorageComposition.openReleaseStorage(
        secrets: secrets,
        openExisting: () async {
          if (!access.nativeReady) {
            throw SharedStoragePlatformException.decode({
              'stage': 'readiness',
              'reason_code': 'migration_deferred',
            });
          }
          return SharedStorageComposition.openExisting(
            access: access,
            nativeMediaCrypto: false,
            requireProfile: true,
          );
        },
        prepareExisting: () =>
            open(restricted: true, migrationFailAt: migrationFailAt),
        openFresh: () async => throw StateError('Fresh bootstrap forbidden'),
      );
  Database db(Directory root) {
    final result = sqlite3.open(
      '${root.path}/${CanonicalDatabase.relativePath}',
      mode: OpenMode.readWrite,
    );
    CanonicalDatabase.configure(
      result,
      access.secrets.values[CanonicalDatabase.keyName] ??
          secrets.values[CanonicalDatabase.keyName]!,
    );
    return result;
  }

  setUp(() async {
    sandbox = Directory(
      (await Directory.systemTemp.createTemp(
        'production-shared-',
      )).resolveSymbolicLinksSync(),
    );
    source = await Directory('${sandbox.path}/private').create();
    target = await Directory('${sandbox.path}/shared').create();
    secrets = _Secrets();
    access = _Access(target);
    storage = null;
    progress.clear();
  });
  tearDown(() async {
    await storage?.dispose();
    await StorageService.resetForTesting();
    await sandbox.delete(recursive: true);
  });

  test(
    'ready shared Runner never queries deprecated native group aliases',
    () async {
      await Legacy3143Fixture(source).create();
      access.secrets.denyLegacyGroupAliases = true;
      storage = await open();
      await storage!.init();
      expect(storage!.promoteLegacyGroupKeys, false);
      expect(storage!.getSettings().get('theme'), 'dark');
      final database = db(target);
      expect(
        database.select('SELECT count(*) AS n FROM chat_messages').single['n'],
        32,
      );
      expect(
        database.select('PRAGMA integrity_check').single.values.first,
        'ok',
      );
      database.close();
      await storage!.dispose();
      storage = await open();
      await storage!.init();
      expect(
        await storage!.getGroupKeys().get(
          'peerlink.group_key_version.v2.group:fixture',
        ),
        1,
      );
    },
  );

  test('fresh creates only shared SQLCipher with no migration UI', () async {
    storage = await open();
    await storage!.init();
    expect(progress, isEmpty);
    expect(
      File('${source.path}/${CanonicalDatabase.relativePath}').existsSync(),
      false,
    );
    expect(access.nativeReady, true);
    expect(access.held, true);
    final database = db(target);
    expect(database.select('PRAGMA integrity_check').single.values.first, 'ok');
    database.close();
    await storage!.dispose();
    expect(access.held, false);
    storage = await open();
    await storage!.init();
    expect(progress, isEmpty);
  });

  test(
    'headless waits for existing identity after fresh canonical readiness',
    () async {
      storage = await open();
      await storage!.init();
      await storage!.dispose();
      storage = null;
      await expectLater(
        SharedStorageComposition.openExisting(
          access: access,
          requireProfile: true,
        ),
        throwsStateError,
      );
      expect(access.held, false);
      expect(
        access.secrets.values.keys.where((key) => key.contains('identity')),
        isEmpty,
      );
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: access.secrets),
      ).initialize();
      storage = await SharedStorageComposition.openExisting(
        access: access,
        requireProfile: true,
        nativeMediaCrypto: false,
      );
      await storage!.initLightweight();
    },
  );

  test(
    'actual-format 3.14.3 directly imports shared SQLCipher/PLM1 once',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      final identity = Map.of(secrets.values);
      await Legacy3143Fixture(source).create();
      storage = await publication();
      await storage!.init();
      expect(storage!.getSettings().get('theme'), 'dark');
      expect(storage!.getContacts().get('peer'), {'name': 'Manual name'});
      for (final entry in identity.entries) {
        expect(access.secrets.values[entry.key], entry.value);
      }
      expect(
        File('${source.path}/${CanonicalDatabase.relativePath}').existsSync(),
        false,
      );
      expect(
        File('${source.path}/sqlite/peerlink_chat.sqlite').existsSync(),
        false,
      );
      expect(
        progress.where((p) => p.stage == StorageMigrationStage.complete),
        hasLength(1),
      );
      final database = db(target);
      expect(
        database.select('SELECT count(*) AS n FROM chat_messages').single['n'],
        32,
      );
      expect(
        database
            .select('SELECT sum(unread_count) AS n FROM chat_summaries')
            .single['n'],
        6,
      );
      final paths = database.select('SELECT payload_json FROM chat_messages');
      for (final row in paths) {
        final path =
            (jsonDecode(row['payload_json'] as String) as Map)['localFilePath'];
        if (path is String && path.isNotEmpty) {
          expect((await storage!.readMediaBytes(path, 8192)).length, 4096);
        }
      }
      database.close();
      await storage!.dispose();
      progress.clear();
      secrets.values['peerlink.chats'] = 'stale-invalid';
      storage = await publication();
      await storage!.init();
      expect(progress, isEmpty);
      expect(storage!.getSettings().get('theme'), 'dark');
    },
  );

  for (final phase in [
    'database_prepared',
    'inventory',
    'references_migrated',
    'canonical_promoted',
    'legacy_cleanup',
  ]) {
    test(
      'publication legacy preparation resumes $phase preserving identity',
      () async {
        await IdentityService(
          keyStore: SecureIdentityKeyStore(secrets: secrets),
        ).initialize();
        final before = Map.of(secrets.values);
        await Legacy3143Fixture(source).create();
        await expectLater(
          publication(migrationFailAt: phase),
          throwsStateError,
        );
        expect(access.held, false);
        storage = await publication();
        await storage!.init();
        for (final entry in before.entries) {
          expect(access.secrets.values[entry.key], entry.value);
        }
        final database = db(target);
        expect(
          database
              .select('SELECT count(*) AS n FROM chat_messages')
              .single['n'],
          32,
        );
        expect(
          database
              .select('SELECT sum(unread_count) AS n FROM chat_summaries')
              .single['n'],
          6,
        );
        database.close();
      },
    );
  }

  test(
    'publication never replaces a missing legacy source with fresh storage',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      final before = Map.of(secrets.values);
      await expectLater(publication(), throwsA(isA<DiagnosticFailure>()));
      expect(secrets.values, before);
      expect(access.secrets.values, isEmpty);
      expect(
        File('${target.path}/${CanonicalDatabase.relativePath}').existsSync(),
        false,
      );
    },
  );
  test(
    'publication support retains the failing migration step through admission wrappers',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      await Legacy3143Fixture(source).create();
      try {
        await publication(migrationFailAt: 'inventory');
        fail('Expected stop');
      } on DiagnosticException catch (failure) {
        expect(
          failure.diagnosticDetails.eventCode,
          DiagnosticEventCode.migrationCheckpoint,
        );
        expect(failure.diagnosticDetails.stage, DiagnosticStage.checkpoint);
        expect(
          failure.diagnosticDetails.checkpoint,
          DiagnosticCheckpoint.storageInventory,
        );
        expect(
          failure.diagnosticDetails.failureKind,
          DiagnosticFailureKind.stateError,
        );
        final support = failure.diagnosticDetails.supportText;
        expect(support, contains('storage_inventory'));
        expect(support, isNot(contains('Injected stop')));
        expect(support, isNot(contains(source.path)));
        expect(support, isNot(contains(target.path)));
        for (final value in secrets.values.values) {
          expect(support, isNot(contains(value)));
        }
      }
      expect(access.held, false);
      final exported = await AppFileLogger.instance.readLog();
      expect(exported, contains('storage_inventory'));
      expect(exported, contains('"failure_kind":"state_error"'));
      expect(exported, isNot(contains('Injected stop')));
      expect(exported, isNot(contains(source.path)));
    },
  );

  test(
    'publication does not silently relocate private canonical state',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      final file = File('${source.path}/${CanonicalDatabase.relativePath}');
      await file.parent.create(recursive: true);
      await file.writeAsString('PRIVATE_CANARY');
      await expectLater(publication(), throwsA(isA<DiagnosticFailure>()));
      expect(await file.readAsString(), 'PRIVATE_CANARY');
      expect(access.secrets.values, isEmpty);
      expect(
        File('${target.path}/${CanonicalDatabase.relativePath}').existsSync(),
        false,
      );
    },
  );
  test(
    'publication rejects orphan canonical key without creating storage',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      secrets.values[CanonicalDatabase.keyName] = 'PRIVATE_CANARY_KEY';
      final before = Map.of(secrets.values);
      await expectLater(
        publication(),
        throwsA(
          isA<DiagnosticFailure>().having(
            (failure) => failure.diagnosticReason,
            'reason',
            DiagnosticReason.canonicalEvidenceMissing,
          ),
        ),
      );
      expect(secrets.values, before);
      expect(access.secrets.values, isEmpty);
      expect(
        File('${target.path}/${CanonicalDatabase.relativePath}').existsSync(),
        false,
      );
    },
  );

  for (final phase in [
    'database_prepared',
    'inventory',
    'references_migrated',
    'canonical_promoted',
    'legacy_cleanup',
  ]) {
    test(
      'direct migration resumes $phase without private canonical copy',
      () async {
        await Legacy3143Fixture(source).create();
        await expectLater(open(migrationFailAt: phase), throwsStateError);
        expect(access.held, false);
        expect(access.nativeReady, false);
        expect(
          File('${source.path}/${CanonicalDatabase.relativePath}').existsSync(),
          false,
        );
        storage = await open();
        await storage!.init();
        expect(storage!.getSettings().get('theme'), 'dark');
      },
    );
  }

  for (final phase in [
    'source_sealed',
    'database_copied',
    'promoted',
    'source_removed',
    'complete',
  ]) {
    test('private canonical relocation resumes $phase with same key', () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      final original = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => source,
      );
      await original.init();
      await original.getSettings().put('preserved', 42);
      await original.dispose();
      final key = secrets.values[CanonicalDatabase.keyName];
      await expectLater(open(failAt: phase), throwsStateError);
      expect(access.held, false);
      storage = await open();
      await storage!.init();
      expect(storage!.getSettings().get('preserved'), 42);
      expect(access.secrets.values[CanonicalDatabase.keyName], key);
      expect(progress, isEmpty);
    });
  }

  test('protected denial never generates keys or marks readiness', () async {
    secrets.denied = true;
    await expectLater(open(), throwsStateError);
    expect(access.nativeReady, false);
    expect(access.secrets.values, isEmpty);
    expect(access.held, false);
  });
  test('orphan WAL fails closed before key creation', () async {
    final wal = File('${source.path}/${CanonicalDatabase.relativePath}-wal');
    await wal.parent.create(recursive: true);
    await wal.writeAsString('synthetic');
    await expectLater(open(), throwsStateError);
    expect(access.secrets.values, isEmpty);
    expect(await wal.readAsString(), 'synthetic');
  });

  test(
    'key without database or staging evidence is unknown, never a fresh profile',
    () async {
      access.secrets.values[CanonicalDatabase.keyName] = List.filled(
        64,
        '1',
      ).join();
      await expectLater(open(), throwsStateError);
      expect(access.nativeReady, false);
      expect(
        File('${target.path}/${CanonicalDatabase.relativePath}').existsSync(),
        false,
      );
      expect(access.secrets.writes, 0);
    },
  );

  test(
    'existing private history, group versions and ciphertext survive relocation',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      await Legacy3143Fixture(source).create();
      final original = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => source,
      );
      await original.init();
      final key = secrets.values[CanonicalDatabase.keyName]!;
      final group = CanonicalGroupKeyStore(
        '${source.path}/${CanonicalDatabase.relativePath}',
        key,
      );
      for (final version in [1, 2]) {
        await group.write({
          '${CanonicalGroupKeyStore.keyPrefix}history': base64Encode(
            List.filled(32, version),
          ),
          '${CanonicalGroupKeyStore.versionPrefix}history': version,
        }, null);
      }
      await original.dispose();
      final objects = <String, List<int>>{};
      await for (final file in Directory(
        '${source.path}/media/objects',
      ).list(recursive: true)) {
        if (file is File) {
          objects[file.path.substring(source.path.length)] = await file
              .readAsBytes();
        }
      }
      progress.clear();
      storage = await open();
      await storage!.init();
      for (final entry in objects.entries) {
        expect(
          await File('${target.path}${entry.key}').readAsBytes(),
          entry.value,
        );
      }
      final sharedGroup = CanonicalGroupKeyStore(
        '${target.path}/${CanonicalDatabase.relativePath}',
        key,
      );
      for (final version in [1, 2]) {
        expect(
          await sharedGroup.readVersion('history', version),
          base64Encode(List.filled(32, version)),
        );
      }
      final database = db(target);
      expect(
        database.select('SELECT count(*) AS n FROM chat_messages').single['n'],
        32,
      );
      expect(
        database
            .select('SELECT sum(unread_count) AS n FROM chat_summaries')
            .single['n'],
        6,
      );
      database.close();
      expect(progress, isEmpty);
    },
  );

  for (final failure in ['missing', 'wrong']) {
    test('$failure existing SQLCipher key never causes regeneration', () async {
      storage = await open();
      await storage!.init();
      await storage!.getSettings().put('survives', 7);
      await storage!.dispose();
      storage = null;
      final original = access.secrets.values[CanonicalDatabase.keyName]!;
      if (failure == 'missing') {
        access.secrets.values.remove(CanonicalDatabase.keyName);
      } else {
        access.secrets.values[CanonicalDatabase.keyName] = List.filled(
          64,
          '0',
        ).join();
      }
      final writes = access.secrets.writes;
      await expectLater(open(), throwsStateError);
      expect(access.secrets.writes, writes);
      access.secrets.values[CanonicalDatabase.keyName] = original;
      storage = await open();
      await storage!.init();
      expect(storage!.getSettings().get('survives'), 7);
    });
  }

  test(
    'interrupted Keychain promotion retries without changing identity',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      final original = Map.of(secrets.values);
      await Legacy3143Fixture(source).create();
      access.secrets.failWriteAt = 2;
      await expectLater(open(), throwsStateError);
      expect(access.nativeReady, false);
      expect(secrets.values, original);
      access.secrets.failWriteAt = null;
      storage = await open();
      await storage!.init();
      for (final entry in original.entries) {
        expect(access.secrets.values[entry.key], entry.value);
      }
    },
  );

  for (final phase in ['before_shared_readiness', 'shared_ready']) {
    test('restart at $phase does not repeat the migration UI', () async {
      await Legacy3143Fixture(source).create();
      await expectLater(open(failAt: phase), throwsStateError);
      progress.clear();
      storage = await open();
      await storage!.init();
      expect(progress, isEmpty);
      expect(storage!.getSettings().get('theme'), 'dark');
    });
  }

  test('NSE/second Runner cannot enter during exclusive preparation', () async {
    await Legacy3143Fixture(source).create();
    var checked = false;
    storage = await SharedStorageComposition.openForeground(
      access: access,
      privateRoot: source,
      privateSecrets: secrets,
      historicalRoots: const [],
      nativeMediaCrypto: false,
      checkpoint: (phase) async {
        if (phase == 'before_shared_readiness') {
          checked = true;
          await expectLater(
            SharedStorageComposition.openExisting(access: access),
            throwsStateError,
          );
        }
      },
    );
    expect(checked, true);
    await storage!.init();
  });

  test('classified route diagnostics exclude private data', () async {
    final lines = <String>[];
    final context = DiagnosticLogger(
      console: lines.add,
      file: (_) {},
      enabled: (_) => true,
    ).context();
    storage = await SharedStorageComposition.openForeground(
      access: access,
      privateRoot: source,
      privateSecrets: secrets,
      historicalRoots: const [],
      nativeMediaCrypto: false,
      diagnostic: context,
    );
    await storage!.init();
    final events = lines
        .where((line) => line.startsWith('{'))
        .map((line) => jsonDecode(line) as Map)
        .toList();
    expect(
      events.where((event) => event['event_code'] == 'STORAGE_ROOT'),
      isNotEmpty,
    );
    expect(
      events.where((event) => event['event_code'] == 'MIGRATION_COMPLETED'),
      isNotEmpty,
    );
    expect(events.map((event) => event['operation_id']).toSet(), {
      context.operationId,
    });
    expect(lines.join(), isNot(contains(sandbox.path)));
    expect(
      lines.join(),
      isNot(contains(access.secrets.values[CanonicalDatabase.keyName]!)),
    );
  });

  test('migration operation_id survives a new startup context', () async {
    await Legacy3143Fixture(source).create();
    final lines = <String>[];
    final logger = DiagnosticLogger(
      console: lines.add,
      file: (_) {},
      enabled: (_) => true,
    );
    final original = logger.context();
    await expectLater(
      SharedStorageComposition.openForeground(
        access: access,
        privateRoot: source,
        privateSecrets: secrets,
        historicalRoots: const [],
        nativeMediaCrypto: false,
        diagnostic: original,
        migrationPhaseObserver: (phase) {
          if (phase == 'references_migrated') throw StateError('Stop');
        },
      ),
      throwsStateError,
    );
    final restarted = logger.context();
    expect(restarted.operationId, isNot(original.operationId));
    lines.clear();
    storage = await SharedStorageComposition.openForeground(
      access: access,
      privateRoot: source,
      privateSecrets: secrets,
      historicalRoots: const [],
      nativeMediaCrypto: false,
      diagnostic: restarted,
    );
    await storage!.init();
    final migrationEvents = lines
        .where((line) => line.startsWith('{'))
        .map((line) => jsonDecode(line) as Map)
        .where(
          (event) => (event['event_code'] as String).startsWith('MIGRATION_'),
        )
        .toList();
    expect(migrationEvents, isNotEmpty);
    expect(migrationEvents.map((event) => event['operation_id']).toSet(), {
      original.operationId,
    });
  });

  test('ready logger exports from the leased shared root', () async {
    storage = await open();
    await storage!.init();
    AppFileLogger.context.event(
      DiagnosticEventCode.storageOpen,
      DiagnosticComponent.storage,
      DiagnosticStage.admission,
      DiagnosticResult.success,
    );
    final exported = await AppFileLogger.instance.readLog();
    expect(exported, contains('STORAGE_OPEN'));
    expect(
      await AppFileLogger.instance.getLogFilePath(),
      startsWith('${target.path}/logs/'),
    );
    expect(
      exported,
      isNot(contains(access.secrets.values[CanonicalDatabase.keyName]!)),
    );
  });

  test(
    'failed migration exports classified checkpoint from shared root without readiness',
    () async {
      await Legacy3143Fixture(source).create();
      await expectLater(
        SharedStorageComposition.openForeground(
          access: access,
          privateRoot: source,
          privateSecrets: secrets,
          historicalRoots: const [],
          nativeMediaCrypto: false,
          migrationPhaseObserver: (phase) {
            if (phase == 'references_migrated') {
              throw const FileSystemException(
                'Synthetic ENOSPC',
                '',
                OSError('No space', 28),
              );
            }
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(access.held, false);
      expect(access.nativeReady, false);
      final log = await AppFileLogger.instance.readLog();
      expect(log, contains('MIGRATION_CHECKPOINT'));
      expect(log, contains('storage_full'));
      expect(log, contains('"result":"failed"'));
      expect(log, isNot(contains(source.path)));
      expect(
        File('${source.path}/sqlite/peerlink_chat.sqlite').existsSync(),
        true,
      );
      storage = await open();
      await storage!.init();
      expect(storage!.getSettings().get('theme'), 'dark');
    },
  );

  for (final osCode in [28, 13]) {
    test(
      'database copy flush errno=$osCode exports actual failure and recovery',
      () async {
        await IdentityService(
          keyStore: SecureIdentityKeyStore(secrets: secrets),
        ).initialize();
        await Legacy3143Fixture(source).create();
        final original = StorageService(
          secretStore: secrets,
          rootDirectoryResolver: () async => source,
        );
        try {
          await original.init();
        } finally {
          await original.dispose();
        }
        final keysBefore = Map.of(secrets.values);
        final fault = RelocationFileFault(
          (path) =>
              path ==
              '${target.path}/${CanonicalDatabase.relativePath}.relocation',
          'flush',
          osCode: osCode,
        );
        await expectLater(fault.run(open), throwsA(isA<FileSystemException>()));
        expect(fault.hits, 1);
        expect(access.held, false);
        expect(access.nativeReady, false);
        final failedLog = await AppFileLogger.instance.readLog();
        final failed = failedLog
            .split('\n')
            .where((line) => line.startsWith('{'))
            .map((line) => jsonDecode(line) as Map)
            .lastWhere(
              (event) =>
                  event['event_code'] == 'RELOCATION_STARTED' &&
                  event['result'] == 'failed',
            );
        expect(
          failed['reason_code'],
          osCode == 28 ? 'storage_full' : 'permission_denied',
        );
        storage = await open();
        await storage!.init();
        expect(access.nativeReady, true);
        expect(secrets.values, keysBefore);
        final exported = await AppFileLogger.instance.readLog();
        final recovery = exported
            .split('\n')
            .where((line) => line.startsWith('{'))
            .map((line) => jsonDecode(line) as Map)
            .where((event) => event['event_code'] == 'MIGRATION_RECOVERY');
        // A failed flush leaves only the encrypted staging file: retry copies it
        // again from the sealed source, without pretending a main DB was adopted.
        expect(recovery, isEmpty);
        final complete = exported
            .split('\n')
            .where((line) => line.startsWith('{'))
            .map((line) => jsonDecode(line) as Map)
            .lastWhere(
              (event) => event['event_code'] == 'RELOCATION_COMPLETED',
            );
        expect(complete['operation_id'], failed['operation_id']);
        expect(complete['result'], 'success');
        expect(exported, isNot(contains(source.path)));
        expect(
          exported,
          isNot(contains(keysBefore[CanonicalDatabase.keyName]!)),
        );
      },
    );
  }

  for (final scenario in [
    (
      phase: 'destination_verified',
      kind: 2,
      method: 2,
      code: 13,
      legacy: false,
    ),
    (
      phase: 'destination_verified',
      kind: 2,
      method: 3,
      code: 1034,
      legacy: false,
    ),
    (phase: 'inventory', kind: 3, method: 2, code: 13, legacy: true),
    (phase: 'inventory', kind: 3, method: 3, code: 1034, legacy: true),
    (phase: 'before_complete', kind: 2, method: 2, code: 13, legacy: true),
    (phase: 'before_complete', kind: 2, method: 3, code: 1034, legacy: true),
  ]) {
    test(
      'native journal ${scenario.phase}/${scenario.method} exports protected failure and recovery',
      () async {
        await IdentityService(
          keyStore: SecureIdentityKeyStore(secrets: secrets),
        ).initialize();
        final identity = Map.of(secrets.values);
        await Legacy3143Fixture(source).create();
        if (!scenario.legacy) {
          final original = StorageService(
            secretStore: secrets,
            rootDirectoryResolver: () async => source,
          );
          try {
            await original.init();
          } finally {
            await original.dispose();
          }
        }
        final vfs = SqlcipherFaultVfs.install(
          vfsCode!,
          '${target.path}/${CanonicalDatabase.relativePath}',
        );
        void observe(String phase) {
          if (phase == scenario.phase) {
            vfs.arm(
              kind: scenario.kind,
              method: scenario.method,
              code: scenario.code,
            );
          }
        }

        try {
          await expectLater(
            SharedStorageComposition.openForeground(
              access: access,
              privateRoot: source,
              privateSecrets: secrets,
              historicalRoots: const [],
              nativeMediaCrypto: false,
              migrationPhaseObserver: observe,
              checkpoint: (phase) async => observe(phase),
            ),
            throwsA(
              isA<SqliteException>().having(
                (e) => e.extendedResultCode,
                'native code',
                scenario.code,
              ),
            ),
          );
          expect(vfs.hits, 1);
          vfs.disarm();
          expect(access.held, false);
          expect(access.nativeReady, false);
          for (final item in identity.entries) {
            expect(secrets.values[item.key], item.value);
          }
          final failureExport = await AppFileLogger.instance.readLog();
          final failed = failureExport
              .split('\n')
              .where((line) => line.startsWith('{'))
              .map((line) => jsonDecode(line) as Map)
              .lastWhere(
                (event) =>
                    event['result'] == 'failed' &&
                    event['reason_code'] ==
                        (scenario.code == 13
                            ? 'storage_full'
                            : 'database_failure'),
              );
          expect(failed['operation_id'], isNotEmpty);
          expect(failed['run_id'], isNotEmpty);
          expect(failed['process_role'], 'runner');
          if (!scenario.legacy) {
            expect(
              File(
                '${source.path}/${CanonicalDatabase.relativePath}',
              ).existsSync(),
              true,
            );
          }
          for (var restart = 0; restart < 2; restart++) {
            storage = await open();
            await storage!.init();
            final data = db(target);
            try {
              expect(
                data.select('PRAGMA integrity_check').single.values.first,
                'ok',
              );
              expect(data.select('PRAGMA cipher_integrity_check'), isEmpty);
              expect(data.select('PRAGMA foreign_key_check'), isEmpty);
              expect(
                data
                    .select('SELECT count(*) AS n FROM chat_messages')
                    .single['n'],
                32,
              );
            } finally {
              data.close();
            }
            expect(storage!.getSettings().get('theme'), 'dark');
            await storage!.dispose();
            storage = null;
          }
          final exported = await AppFileLogger.instance.readLog();
          final completed = exported
              .split('\n')
              .where((line) => line.startsWith('{'))
              .map((line) => jsonDecode(line) as Map)
              .lastWhere(
                (event) =>
                    event['event_code'] ==
                    (scenario.legacy
                        ? 'MIGRATION_COMPLETED'
                        : 'RELOCATION_COMPLETED'),
              );
          expect(completed['operation_id'], failed['operation_id']);
          expect(exported, isNot(contains(source.path)));
          expect(
            exported,
            isNot(contains(access.secrets.values[CanonicalDatabase.keyName]!)),
          );
        } finally {
          await storage?.dispose();
          storage = null;
          vfs.disarm();
          vfs.dispose();
        }
      },
    );
  }

  test(
    'relocation checkpoints export from protected target while private sink is suspended',
    () async {
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: secrets),
      ).initialize();
      final original = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => source,
      );
      await original.init();
      await original.dispose();
      await expectLater(open(failAt: 'database_copied'), throwsStateError);
      final log = await AppFileLogger.instance.readLog();
      expect(log, contains('RELOCATION_CHECKPOINT'));
      expect(log, contains('database_copied'));
      expect(log, contains('"result":"failed"'));
      expect(log, isNot(contains(source.path)));
      storage = await open();
      await storage!.init();
    },
  );
}
