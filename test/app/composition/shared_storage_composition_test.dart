// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/composition/shared_storage_composition.dart';
import 'package:peerlink/app/composition/ios_nse_relay_catchup_composition.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/platform/shared_storage_access.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/existing_identity_key_store.dart';
import 'package:sqlite3/sqlite3.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  bool locked = false;
  int writes = 0;
  void Function()? onRead;
  @override
  Future<String?> read(String key) async {
    onRead?.call();
    if (locked) throw StateError('Protected data unavailable');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _Access implements SharedStorageAccess {
  _Access(this.root);
  final Directory root;
  final secrets = _Secrets();
  bool held = false;
  bool protected = true;
  bool entitled = true;
  int releases = 0;
  @override
  Future<SharedStorageHandle> acquire({required bool requireReady}) async {
    if (!entitled || held) throw StateError('Shared admission unavailable');
    final ready = await File(
      '${root.path}/${CanonicalSharedRelocation.sharedReadyPath}',
    ).exists();
    if (requireReady && !ready) {
      throw StateError('Shared readiness unavailable');
    }
    held = true;
    return _Handle(this, ready);
  }
}

class _Handle implements SharedStorageHandle {
  _Handle(this.access, this.nativeReady);
  final _Access access;
  @override
  final bool nativeReady;
  @override
  Directory get root => access.root;
  @override
  SecretStore get secrets => access.secrets;
  @override
  Future<void> verifyProtection() async {
    if (!access.protected) throw StateError('Protection unavailable');
  }

  @override
  Future<void> release() async {
    access.held = false;
    access.releases++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory sandbox, source, target;
  late _Secrets secrets;
  late _Access access;
  late String peerId, mediaPath;
  late StorageService privateStorage;

  Future<void> relocate() => SharedStorageComposition.relocate(
    access: access,
    privateRoot: source,
    privateSecrets: secrets,
    quiesce: privateStorage.dispose,
    checkpoint: (_) async {},
    nativeMediaCrypto: false,
  );
  Future<T> receive<T>(Future<T> Function(SharedInboundStorage) run) =>
      SharedStorageComposition.withInbound(
        access: access,
        run: run,
        settingsKeys: ['peerlink.notification_text_preview.v1'],
      );

  setUp(() async {
    sandbox = Directory(
      (await Directory.systemTemp.createTemp(
        'shared-composition-',
      )).resolveSymbolicLinksSync(),
    );
    source = await Directory('${sandbox.path}/private').create();
    target = await Directory('${sandbox.path}/shared').create();
    secrets = _Secrets();
    access = _Access(target);
    final identity = IdentityService(
      keyStore: SecureIdentityKeyStore(secrets: secrets),
    );
    await identity.initialize();
    peerId = identity.nodeId;
    privateStorage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => source,
    );
    await privateStorage.init();
    await privateStorage.getSettings().put(
      'peerlink.notification_text_preview.v1',
      true,
    );
    mediaPath = await privateStorage.saveMediaBytes(
      peerId: 'synthetic-peer',
      messageId: 'synthetic-message',
      fileName: 'synthetic.bin',
      bytes: Uint8List.fromList([1, 2, 3, 4]),
    );
    final history = CanonicalGroupKeyStore(
      '${source.path}/${CanonicalDatabase.relativePath}',
      secrets.values[CanonicalDatabase.keyName]!,
    );
    for (final version in [1, 2]) {
      await history.write({
        '${CanonicalGroupKeyStore.keyPrefix}g': base64Encode(
          List.filled(32, version),
        ),
        '${CanonicalGroupKeyStore.versionPrefix}g': version,
      }, null);
    }
  });
  tearDown(() async {
    await privateStorage.dispose();
    ApplicationPersistence.resetForTesting();
    await sandbox.delete(recursive: true);
  });

  test(
    'cancel during protected admission stops before identity/storage bootstrap',
    () async {
      await relocate();
      final cancellation = InboundCancellation();
      var reads = 0;
      access.secrets.onRead = () {
        reads++;
        cancellation.cancel();
      };
      final execution = InboundExecution(
        deadline: DateTime.now().add(const Duration(seconds: 18)),
        cancellation: cancellation,
      );
      final result = await IosNseRelayCatchupComposition.withSharedStorage(
        access: access,
        execution: execution,
        notify: (_) async => fail('No notification after cancel'),
      );
      expect(result.status, InboundRunStatus.cancelled);
      expect(reads, 1);
      expect(execution.diagnostics, isEmpty);
      expect(access.held, false);
    },
  );

  for (final denial in ['storage', 'keychain']) {
    test(
      'Relay composition $denial denial releases lease without network',
      () async {
        await relocate();
        final diagnosticLines = <String>[];
        final logger = DiagnosticLogger(
          console: (_) {},
          file: diagnosticLines.add,
          enabled: (_) => true,
        );
        final execution = InboundExecution(
          diagnostic: logger.context(),
          deadline: DateTime.now().add(const Duration(seconds: 18)),
          cancellation: InboundCancellation(),
        );
        if (denial == 'storage') access.entitled = false;
        if (denial == 'keychain') access.secrets.locked = true;
        var notified = false;
        final result = await IosNseRelayCatchupComposition.withSharedStorage(
          access: access,
          execution: execution,
          notify: (_) async {
            notified = true;
          },
        );
        expect(result.status, InboundRunStatus.storageUnavailable);
        expect(execution.diagnostics, {
          denial == 'keychain'
              ? InboundDiagnostic.keychainUnavailable
              : InboundDiagnostic.storageUnavailable,
        });
        expect(notified, false);
        expect(access.held, false);
        final records = diagnosticLines
            .map((line) => jsonDecode(line) as Map)
            .toList();
        expect(
          records.any(
            (record) =>
                record['reason_code'] ==
                (denial == 'keychain'
                    ? 'keychain_unavailable'
                    : 'storage_unavailable'),
          ),
          isTrue,
        );
        expect(records.last['result'], 'deferred');
        expect(
          records.every(
            (record) =>
                record['operation_id'] == execution.diagnostic.operationId,
          ),
          isTrue,
        );
      },
    );
  }

  test(
    'real SQLCipher/PLM1 relocation opens same identity/settings/history with no private fallback',
    () async {
      final signing = secrets.values[IdentityService.signingKeyStorageKey];
      await relocate();
      expect(access.held, false);
      expect(
        await File('${source.path}/${CanonicalDatabase.relativePath}').exists(),
        false,
      );
      expect(mediaPath, isNotEmpty);
      final result = await receive((scope) async {
        expect(access.held, true);
        expect(scope.identity.nodeId, peerId);
        expect(
          scope.storage.getSettings().get(
            'peerlink.notification_text_preview.v1',
          ),
          true,
        );
        final history = CanonicalGroupKeyStore(
          '${target.path}/${CanonicalDatabase.relativePath}',
          access.secrets.values[CanonicalDatabase.keyName]!,
        );
        expect(
          await history.readVersion('g', 1),
          base64Encode(List.filled(32, 1)),
        );
        expect(
          await history.readVersion('g', 2),
          base64Encode(List.filled(32, 2)),
        );
        return 7;
      });
      expect(result, 7);
      expect(access.held, false);
      expect(
        access.secrets.values[IdentityService.signingKeyStorageKey],
        signing,
      );
      expect(secrets.values[IdentityService.signingKeyStorageKey], signing);
      await relocate(); // N+1 does not import private keys or replay history.
      await receive((scope) async => expect(scope.identity.nodeId, peerId));
    },
  );

  test(
    'lease lives through awaited work and concurrent engine is denied',
    () async {
      await relocate();
      final started = Completer<void>(), finish = Completer<void>();
      final work = receive((scope) async {
        started.complete();
        await finish.future;
      });
      await started.future;
      await expectLater(
        receive((_) async => fail('Concurrent admission')),
        throwsStateError,
      );
      expect(access.held, true);
      finish.complete();
      await work;
      expect(access.held, false);
      await expectLater(
        ApplicationPersistence.withMutationLock('probe', () async {}),
        throwsStateError,
      );
    },
  );

  for (final denial in [
    'entitlement',
    'native',
    'locked',
    'missing-key',
    'wrong-sqlcipher-key',
    'journal',
    'group-journal',
  ]) {
    test(
      '$denial denies before network callback and preserves identity',
      () async {
        await relocate();
        final signing =
            access.secrets.values[IdentityService.signingKeyStorageKey];
        switch (denial) {
          case 'entitlement':
            access.entitled = false;
          case 'native':
            await File(
              '${target.path}/${CanonicalSharedRelocation.sharedReadyPath}',
            ).delete();
          case 'locked':
            access.secrets.locked = true;
          case 'missing-key':
            access.secrets.values.remove(
              IdentityService.agreementKeyStorageKey,
            );
          case 'wrong-sqlcipher-key':
            access.secrets.values[CanonicalDatabase.keyName] = 'b' * 64;
          case 'journal':
          case 'group-journal':
            final db = sqlite3.open(
              '${target.path}/${CanonicalDatabase.relativePath}',
            );
            CanonicalDatabase.configure(
              db,
              access.secrets.values[CanonicalDatabase.keyName]!,
            );
            db.execute(
              denial == 'journal'
                  ? "UPDATE canonical_shared_relocation SET phase='copying'"
                  : "UPDATE group_key_promotion SET phase='pending'",
            );
            db.close();
        }
        var reachedNetwork = false;
        await expectLater(
          receive((_) async {
            reachedNetwork = true;
          }),
          throwsA(anything),
        );
        expect(reachedNetwork, false);
        expect(access.held, false);
        expect(
          access.secrets.values[IdentityService.signingKeyStorageKey],
          signing,
        );
      },
    );
  }

  test(
    'readiness copied to another root cannot create or open a second DB',
    () async {
      await relocate();
      final otherRoot = await Directory('${sandbox.path}/other').create();
      final marker = File(
        '${otherRoot.path}/${CanonicalSharedRelocation.sharedReadyPath}',
      );
      await marker.parent.create(recursive: true);
      await marker.writeAsString('complete');
      final otherAccess = _Access(otherRoot);
      otherAccess.secrets.values.addAll(access.secrets.values);
      await expectLater(
        SharedStorageComposition.withInbound(
          access: otherAccess,
          settingsKeys: const [],
          run: (_) async => fail('Wrong shared root admitted'),
        ),
        throwsA(anything),
      );
      expect(otherAccess.held, false);
      expect(
        File(
          '${otherRoot.path}/${CanonicalDatabase.relativePath}',
        ).existsSync(),
        false,
      );
      await receive((scope) async => expect(scope.identity.nodeId, peerId));
    },
  );

  test('corrupt relocated PLM1 never permits source cleanup', () async {
    await expectLater(
      SharedStorageComposition.relocate(
        access: access,
        privateRoot: source,
        privateSecrets: secrets,
        quiesce: privateStorage.dispose,
        nativeMediaCrypto: false,
        checkpoint: (phase) async {
          if (phase == 'media_transferred') {
            final files = await Directory(
              '${target.path}/media/objects',
            ).list(recursive: true).where((e) => e is File).toList();
            if (files.isNotEmpty) {
              await File(files.first.path).writeAsBytes([0]);
            }
          }
        },
      ),
      throwsA(anything),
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
  });

  test(
    'existing identity adapter never generates missing or corrupt identity',
    () async {
      for (final key in ExistingIdentityKeyStore.requiredKeys) {
        final copy = _Secrets()..values.addAll(secrets.values);
        copy.values.remove(key);
        final existing = IdentityService(
          keyStore: ExistingIdentityKeyStore(copy),
        );
        await expectLater(existing.initialize(), throwsA(anything));
        expect(copy.writes, 0);
      }
    },
  );
}
