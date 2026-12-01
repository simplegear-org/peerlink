// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/composition/shared_storage_composition.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/existing_identity_key_store.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/platform/ios_shared_storage_access.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  int writes = 0;
  Object? readFailure;
  @override
  Future<String?> read(String key) async {
    if (readFailure != null) throw readFailure!;
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    writes++;
    values.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Secrets source;
  late List<String> logs;
  late DiagnosticContext context;
  setUp(() async {
    source = _Secrets();
    await IdentityService(
      keyStore: SecureIdentityKeyStore(secrets: source),
    ).initialize();
    source.writes = 0;
    logs = [];
    context = DiagnosticLogger(
      console: logs.add,
      file: logs.add,
      enabled: (_) => true,
    ).context();
  });
  test(
    'unchanged existing identity admits without writing any secret',
    () async {
      final before = Map.of(source.values);
      var opens = 0;
      final storage = StorageService(secretStore: source);
      final result = await SharedStorageComposition.openPreservingIdentity(
        secrets: source,
        diagnostic: context,
        open: () async {
          opens++;
          return storage;
        },
      );
      expect(identical(result, storage), true);
      expect(opens, 1);
      expect(source.writes, 0);
      expect(source.values, before);
      final serialized = jsonEncode(logs);
      for (final value in source.values.values) {
        expect(serialized, isNot(contains(value)));
      }
      expect(serialized, contains(context.operationId));
      expect(serialized, contains('STORAGE_KEY'));
      await storage.dispose();
    },
  );
  for (final key in ExistingIdentityKeyStore.requiredKeys) {
    test('missing required item denies before opening storage: $key', () async {
      source.values.remove(key);
      var opened = false;
      await expectLater(
        SharedStorageComposition.openPreservingIdentity(
          secrets: source,
          diagnostic: context,
          open: () async {
            opened = true;
            return StorageService(secretStore: source);
          },
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(opened, false);
      expect(source.writes, 0);
      expect(jsonEncode(logs), contains('keychain_unavailable'));
    });
  }
  test(
    'replacement identity is rejected and opened storage released',
    () async {
      final other = _Secrets();
      await IdentityService(
        keyStore: SecureIdentityKeyStore(secrets: other),
      ).initialize();
      other.writes = 0;
      var released = false;
      final storage = StorageService(
        secretStore: other,
        releaseRoot: () async {
          released = true;
        },
      );
      await expectLater(
        SharedStorageComposition.openPreservingIdentity(
          secrets: source,
          diagnostic: context,
          open: () async => storage,
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(released, true);
      expect(source.writes, 0);
      expect(other.writes, 0);
      expect(jsonEncode(logs), contains('integrity_mismatch'));
    },
  );
  test('malformed stored key fails without generating a replacement', () async {
    source.values[IdentityService.signingKeyStorageKey] = 'PRIVATE_CANARY';
    var opened = false;
    await expectLater(
      SharedStorageComposition.openPreservingIdentity(
        secrets: source,
        diagnostic: context,
        open: () async {
          opened = true;
          return StorageService(secretStore: source);
        },
      ),
      throwsA(isA<DiagnosticFailure>()),
    );
    expect(opened, false);
    expect(source.writes, 0);
    expect(jsonEncode(logs), isNot(contains('PRIVATE_CANARY')));
    expect(jsonEncode(logs), contains('invalid_envelope'));
  });
  test(
    'archive and updater preserve existing identity without fresh bootstrap',
    () async {
      for (final existingOnly in [false, true]) {
        var fresh = false;
        final storage = StorageService(secretStore: source);
        final result = await SharedStorageComposition.openReleaseStorage(
          secrets: source,
          existingOnly: existingOnly,
          diagnostic: context,
          openExisting: () async => storage,
          openFresh: () async {
            fresh = true;
            return storage;
          },
        );
        expect(identical(result, storage), true);
        expect(fresh, false);
        expect(source.writes, 0);
        await storage.dispose();
      }
    },
  );
  for (final failure in [
    {'stage': 'root', 'reason_code': 'root_missing'},
    {'stage': 'readiness', 'reason_code': 'migration_deferred'},
  ]) {
    test(
      'publication prepares legacy state after $failure without fresh bootstrap',
      () async {
        var preparations = 0;
        final before = Map.of(source.values);
        final storage = StorageService(secretStore: source);
        final result = await SharedStorageComposition.openReleaseStorage(
          secrets: source,
          requireExistingIdentity: true,
          diagnostic: context,
          openExisting: () async =>
              throw SharedStoragePlatformException.decode(failure),
          prepareExisting: () async {
            preparations++;
            return storage;
          },
          openFresh: () async => throw StateError('Fresh bootstrap forbidden'),
        );
        expect(result, same(storage));
        expect(preparations, 1);
        expect(source.values, before);
        expect(source.writes, 0);
        expect(jsonEncode(logs), contains('release_preparation'));
        expect(jsonEncode(logs), contains(context.operationId));
        await storage.dispose();
      },
    );
  }
  for (final reason in [
    'root_missing',
    'keychain_unavailable',
    'protection_class_mismatch',
    'integrity_failure',
    'storage_full',
    'permission_denied',
  ]) {
    for (final existingOnly in [false, true]) {
      if (reason == 'root_missing' && !existingOnly) continue;
      test(
        'preparation denied for $reason existingOnly=$existingOnly',
        () async {
          var preparations = 0;
          await expectLater(
            SharedStorageComposition.openReleaseStorage(
              secrets: source,
              diagnostic: context,
              existingOnly: existingOnly,
              openExisting: () async =>
                  throw SharedStoragePlatformException.decode({
                    'stage': 'root',
                    'reason_code': reason,
                  }),
              prepareExisting: () async {
                preparations++;
                return StorageService(secretStore: source);
              },
              openFresh: () async =>
                  throw StateError('Fresh bootstrap forbidden'),
            ),
            throwsA(isA<SharedStoragePlatformException>()),
          );
          expect(preparations, 0);
          expect(source.writes, 0);
        },
      );
    }
  }
  test(
    'failed preparation is terminal without fresh retry or secret disclosure',
    () async {
      var preparations = 0;
      await expectLater(
        SharedStorageComposition.openReleaseStorage(
          secrets: source,
          diagnostic: context,
          openExisting: () async => throw SharedStoragePlatformException.decode(
            {'stage': 'root', 'reason_code': 'root_missing'},
          ),
          prepareExisting: () async {
            preparations++;
            throw CanonicalRelocationFailure(
              DiagnosticReason.migrationDeferred,
            );
          },
          openFresh: () async => throw StateError('Fresh bootstrap forbidden'),
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(preparations, 1);
      expect(source.writes, 0);
      final serialized = jsonEncode(logs);
      expect(serialized, contains('release_preparation'));
      expect(serialized, contains('migration_deferred'));
      for (final value in source.values.values) {
        expect(serialized, isNot(contains(value)));
      }
    },
  );
  for (final stage in ['configuration', 'container', 'lease', 'unknown']) {
    test(
      'coarse diagnostic stage does not authorize preparation: $stage',
      () async {
        await expectLater(
          SharedStorageComposition.openReleaseStorage(
            secrets: source,
            diagnostic: context,
            openExisting: () async =>
                throw SharedStoragePlatformException.decode({
                  'stage': stage,
                  'reason_code': stage == 'container'
                      ? 'root_missing'
                      : 'migration_deferred',
                }),
            prepareExisting: () async =>
                throw StateError('Preparation forbidden'),
            openFresh: () async => throw StateError('Fresh forbidden'),
          ),
          throwsA(isA<SharedStoragePlatformException>()),
        );
        expect(source.writes, 0);
      },
    );
  }
  test(
    'fresh archive delegates to original bootstrap; updater refuses empty identity',
    () async {
      source.values.clear();
      var fresh = 0;
      final storage = StorageService(secretStore: source);
      Future<StorageService> existing() async =>
          throw StateError('Must not open');
      Future<StorageService> create() async {
        fresh++;
        return storage;
      }

      await SharedStorageComposition.openReleaseStorage(
        secrets: source,
        openExisting: existing,
        openFresh: create,
        diagnostic: context,
      );
      expect(fresh, 1);
      await expectLater(
        SharedStorageComposition.openReleaseStorage(
          secrets: source,
          existingOnly: true,
          openExisting: existing,
          openFresh: create,
          diagnostic: context,
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(fresh, 1);
      expect(source.writes, 0);
      await storage.dispose();
    },
  );
  test(
    'local migration without identity cannot create a fresh profile',
    () async {
      source.values.clear();
      var opened = false;
      Future<StorageService> forbidden() async {
        opened = true;
        throw StateError('Unexpected storage open');
      }

      await expectLater(
        SharedStorageComposition.openReleaseStorage(
          secrets: source,
          requireExistingIdentity: true,
          openExisting: forbidden,
          prepareExisting: forbidden,
          openFresh: forbidden,
          diagnostic: context,
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(opened, false);
      expect(source.writes, 0);
    },
  );
  test(
    'partial identity or orphaned database key never falls back to fresh',
    () async {
      for (final key in [
        ...ExistingIdentityKeyStore.requiredKeys,
        CanonicalDatabase.keyName,
      ]) {
        source.values
          ..clear()
          ..[key] = 'PRIVATE_CANARY';
        var opened = false;
        Future<StorageService> open() async {
          opened = true;
          throw StateError('Must not open');
        }

        await expectLater(
          SharedStorageComposition.openReleaseStorage(
            secrets: source,
            openExisting: open,
            openFresh: open,
            diagnostic: context,
          ),
          throwsA(isA<DiagnosticFailure>()),
        );
        expect(opened, false);
        expect(source.writes, 0);
        expect(jsonEncode(logs), isNot(contains('PRIVATE_CANARY')));
        expect(jsonEncode(logs), contains(context.operationId));
      }
    },
  );
  test(
    'release keychain failure is classified without opening storage',
    () async {
      source.readFailure = StateError('PRIVATE_CANARY');
      var opened = false;
      Future<StorageService> open() async {
        opened = true;
        throw StateError('Must not open');
      }

      await expectLater(
        SharedStorageComposition.openReleaseStorage(
          secrets: source,
          openExisting: open,
          openFresh: open,
          diagnostic: context,
        ),
        throwsA(isA<DiagnosticFailure>()),
      );
      expect(opened, false);
      expect(source.writes, 0);
      expect(jsonEncode(logs), contains('keychain_unavailable'));
      expect(jsonEncode(logs), contains(context.operationId));
      expect(jsonEncode(logs), isNot(contains('PRIVATE_CANARY')));
    },
  );
}
