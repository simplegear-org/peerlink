// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';
import 'package:path_provider/path_provider.dart';
import '../../core/platform/ios_shared_storage_access.dart';
import '../../core/platform/ios_update_readiness.dart';
import '../../core/platform/shared_storage_access.dart';
import '../../core/runtime/application_persistence.dart';
import '../../core/runtime/canonical_database.dart';
import '../../core/runtime/canonical_group_key_store.dart';
import '../../core/runtime/canonical_storage_migration.dart';
import '../../core/runtime/storage_service.dart';
import '../../core/runtime/storage_migration_progress.dart';
import '../../core/runtime/storage_service_paths.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../../core/runtime/app_file_logger.dart';
import '../../core/runtime/group_key_promotion.dart';
import '../../core/security/secret_store.dart';
import '../../core/security/shared_secret_promotion.dart';
import '../../core/security/existing_identity_key_store.dart';
import '../../core/security/identity_service.dart';
import '../../core/security/session_manager.dart';
import '../../core/security/session_crypto.dart';
import '../../core/security/signature_service.dart';
import '../../features/media/infrastructure/canonical_media_store.dart';

/// Prepared capabilities for the EXISTING bounded Reliable/Chat composition.
/// No second runtime, repository, queue, transport or notification owner.
class SharedInboundStorage {
  const SharedInboundStorage(this.storage, this.identity, this.sessions);
  final StorageService storage;
  final IdentityService identity;
  final SessionManager sessions;
}

class SharedProtectedStateUnavailable implements Exception {
  const SharedProtectedStateUnavailable();
}

class SharedStorageComposition {
  const SharedStorageComposition._();

  static Future<StorageService> openProductionRunner({
    required bool foreground,
    bool existingOnly = false,
    void Function(StorageMigrationProgress)? onMigrationProgress,
  }) async {
    final access = IosSharedStorageAccess();
    if (foreground && const bool.fromEnvironment('PEERLINK_RELEASE_STORAGE')) {
      return openReleaseStorage(
        secrets: const PlatformSecretStore(),
        existingOnly: existingOnly,
        requireExistingIdentity: const bool.fromEnvironment(
          'PEERLINK_REQUIRE_EXISTING_IDENTITY',
        ),
        openExisting: () => openExisting(access: access, requireProfile: true),
        prepareExisting: () async {
          final support = Directory(
            await (await getApplicationSupportDirectory())
                .resolveSymbolicLinks(),
          );
          return openForeground(
            access: access,
            privateRoot: Directory('${support.path}/peerlink'),
            privateSecrets: const PlatformSecretStore(),
            onMigrationProgress: onMigrationProgress,
            allowFresh: false,
            allowPrivateRelocation: false,
            capturePreparationFailures: true,
          );
        },
        openFresh: () async {
          final support = Directory(
            await (await getApplicationSupportDirectory())
                .resolveSymbolicLinks(),
          );
          return openForeground(
            access: access,
            privateRoot: Directory('${support.path}/peerlink'),
            privateSecrets: const PlatformSecretStore(),
            onMigrationProgress: onMigrationProgress,
          );
        },
      );
    }
    Future<StorageService> open() async {
      if (!foreground || existingOnly) {
        return openExisting(access: access, requireProfile: true);
      }
      final support = Directory(
        await (await getApplicationSupportDirectory()).resolveSymbolicLinks(),
      );
      return openForeground(
        access: access,
        privateRoot: Directory('${support.path}/peerlink'),
        privateSecrets: const PlatformSecretStore(),
        onMigrationProgress: onMigrationProgress,
      );
    }

    if (foreground &&
        const bool.fromEnvironment('PEERLINK_REQUIRE_EXISTING_IDENTITY')) {
      final context = AppFileLogger.context;
      final storage = await openPreservingIdentity(
        secrets: const PlatformSecretStore(),
        open: open,
        diagnostic: context,
      );
      await IosUpdateReadiness.publish(
        directory: () async => Directory(
          await (await getApplicationSupportDirectory()).resolveSymbolicLinks(),
        ),
        buildNumber: const String.fromEnvironment(
          'PEERLINK_UPDATE_BUILD_NUMBER',
        ),
        context: context,
      );
      return storage;
    }
    return open();
  }

  /// Preserve existing identity. Automatic publication builds may prepare
  /// legacy/shared state through the migration owner, never a fresh fallback.
  /// Update-only builds still require already admitted shared storage.
  static Future<StorageService> openReleaseStorage({
    required SecretStore secrets,
    required Future<StorageService> Function() openExisting,
    required Future<StorageService> Function() openFresh,
    Future<StorageService> Function()? prepareExisting,
    bool existingOnly = false,
    bool requireExistingIdentity = false,
    DiagnosticContext? diagnostic,
  }) async {
    final context = diagnostic ?? AppFileLogger.context;
    final existing = await AppFileLogger.instance.withFileWritesSuspended(
      () => context.trace(
        DiagnosticEventCode.storageKey,
        DiagnosticComponent.storage,
        DiagnosticStage.keychain,
        () async {
          var found = existingOnly || requireExistingIdentity;
          for (final key in {
            CanonicalDatabase.keyName,
            ...ExistingIdentityKeyStore.requiredKeys,
          }) {
            if (await secrets.read(key).timeout(const Duration(seconds: 5)) !=
                null) {
              found = true;
            }
          }
          return found;
        },
        classify: (_) => DiagnosticReason.keychainUnavailable,
        captureFailure: true,
      ),
    );
    if (existing) {
      return openPreservingIdentity(
        secrets: secrets,
        open: () async {
          try {
            return await openExisting();
          } on SharedStoragePlatformException catch (failure) {
            final missingRoot =
                failure.point == SharedStorageFailurePoint.root &&
                failure.diagnosticReason == DiagnosticReason.rootMissing;
            final pendingReadiness =
                failure.point == SharedStorageFailurePoint.readiness &&
                failure.diagnosticReason == DiagnosticReason.migrationDeferred;
            if (existingOnly ||
                prepareExisting == null ||
                !(missingRoot || pendingReadiness)) {
              rethrow;
            }
            return context.trace(
              DiagnosticEventCode.storageAdmission,
              DiagnosticComponent.storage,
              DiagnosticStage.admission,
              prepareExisting,
              checkpoint: DiagnosticCheckpoint.releasePreparation,
              captureFailure: true,
            );
          }
        },
        diagnostic: context,
      );
    }
    return openFresh();
  }

  static Future<void> publishReleaseReadiness() async {
    if (!Platform.isIOS ||
        !const bool.fromEnvironment('PEERLINK_RELEASE_STORAGE')) {
      return;
    }
    await IosUpdateReadiness.publish(
      directory: () async => Directory(
        await (await getApplicationSupportDirectory()).resolveSymbolicLinks(),
      ),
      buildNumber: const String.fromEnvironment('PEERLINK_UPDATE_BUILD_NUMBER'),
      context: AppFileLogger.context,
    );
  }

  /// Update-only foreground admission. Verify the existing identity before any
  /// root preparation, then compare root items and derived identity after open.
  /// ExistingIdentityKeyStore cannot generate/persist replacement identity.
  static Future<StorageService> openPreservingIdentity({
    required SecretStore secrets,
    required Future<StorageService> Function() open,
    DiagnosticContext? diagnostic,
  }) async {
    final context = diagnostic ?? AppFileLogger.context;
    Future<List<String>> snapshot(SecretStore source) async {
      final keyStore = ExistingIdentityKeyStore(source);
      final roots = <String>[];
      for (final key in [
        IdentityService.signingKeyStorageKey,
        IdentityService.agreementKeyStorageKey,
        IdentityService.installIdStorageKey,
      ]) {
        roots.add((await keyStore.read(key))!);
      }
      final identity = IdentityService(keyStore: keyStore);
      await identity.initialize();
      return [
        ...roots,
        identity.nodeId,
        identity.activeAccountId,
        identity.homeAccountId,
        jsonEncode(identity.identityBundleV3Json),
      ];
    }

    DiagnosticReason classify(Object failure) {
      final reason = classifyDiagnosticError(failure);
      return reason == DiagnosticReason.unclassifiedError
          ? DiagnosticReason.keychainUnavailable
          : reason;
    }

    return context.run(() async {
      final before = await AppFileLogger.instance.withFileWritesSuspended(
        () => context.trace(
          DiagnosticEventCode.storageKey,
          DiagnosticComponent.storage,
          DiagnosticStage.keychain,
          () => snapshot(secrets),
          classify: classify,
          captureFailure: true,
        ),
      );
      final storage = await open();
      try {
        await context.trace(
          DiagnosticEventCode.storageKey,
          DiagnosticComponent.storage,
          DiagnosticStage.validation,
          () async {
            final after = await snapshot(storage.secretStore);
            if (before.length != after.length ||
                List.generate(
                  before.length,
                  (i) => before[i] == after[i],
                ).contains(false)) {
              throw CanonicalRelocationFailure(
                DiagnosticReason.integrityMismatch,
              );
            }
          },
          classify: classify,
          captureFailure: true,
        );
        return storage;
      } catch (_) {
        await storage.dispose();
        rethrow;
      }
    });
  }

  /// Stage 1 foreground bootstrap. The caller has not created any private
  /// repositories/workers yet. Native EX excludes all shared consumers; the
  /// source mutation lease excludes cooperating private background writers.
  /// No application version or unverified native marker chooses the route.
  static Future<StorageService> openForeground({
    required SharedStorageAccess access,
    required Directory privateRoot,
    required SecretStore privateSecrets,
    List<Directory>? historicalRoots,
    void Function(StorageMigrationProgress)? onMigrationProgress,
    void Function(String)? migrationPhaseObserver,
    Future<void> Function(String)? checkpoint,
    bool nativeMediaCrypto = true,
    bool allowFresh = true,
    bool allowPrivateRelocation = true,
    bool capturePreparationFailures = false,
    DiagnosticContext? diagnostic,
  }) async {
    final context = diagnostic ?? AppFileLogger.context;
    return context.run(
      () => context.trace(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.admission,
        () async {
          final shared = await access.acquire(requireReady: false);
          StorageService? preparing;
          // Recovery after source unlink still uses the original private
          // mutation inode; do not introduce a foreign file in the candidate.
          final mutationRoot = Directory('${privateRoot.path}/secure_storage');
          final sources =
              historicalRoots ??
              StorageServicePaths.historicalStorageRoots(privateRoot);
          late Future<void> Function() prepareDirect;
          prepareDirect = () async {
            final candidates = <Directory>[];
            for (final root in [privateRoot, ...sources]) {
              if (!await root.exists()) continue;
              final secure = Directory('${root.path}/secure_storage');
              if (await File(
                    '${root.path}/sqlite/peerlink_chat.sqlite',
                  ).exists() ||
                  await secure.exists() &&
                      await secure.list().any(
                        (entry) => entry.path.endsWith('.json'),
                      )) {
                if (!candidates.any((entry) => entry.path == root.path)) {
                  candidates.add(root);
                }
              }
            }
            if (candidates.length > 1) {
              throw StateError('Ambiguous legacy storage roots');
            }
            final existingKey = await context.trace(
              DiagnosticEventCode.storageKey,
              DiagnosticComponent.storage,
              DiagnosticStage.keychain,
              () async =>
                  await shared.secrets.read(CanonicalDatabase.keyName) !=
                      null ||
                  await privateSecrets.read(CanonicalDatabase.keyName) != null,
              classify: (_) => DiagnosticReason.keychainUnavailable,
            );
            if (candidates.isEmpty &&
                (existingKey || !allowFresh) &&
                !await File(
                  '${shared.root.path}/${CanonicalDatabase.relativePath}',
                ).exists() &&
                !await File(
                  '${shared.root.path}/${CanonicalDatabase.relativePath}.stage',
                ).exists()) {
              if (!allowFresh && !existingKey) {
                throw CanonicalRelocationFailure(
                  DiagnosticReason.migrationDeferred,
                );
              }
              throw StateError('Canonical key exists without storage evidence');
            }
            final source = candidates.singleOrNull ?? privateRoot;
            _route(
              context,
              candidates.isEmpty
                  ? allowFresh
                        ? DiagnosticCheckpoint.freshShared
                        : DiagnosticCheckpoint.partialMigration
                  : DiagnosticCheckpoint.legacyShared,
            );
            await _promote(
              context,
              privateSecrets,
              shared.secrets,
              required: const {},
              optional: {...SharedSecretPromotion.profileKeys},
              sourceItemsOnly: true,
            );
            final secrets = _ForegroundMigrationSecrets(
              shared.secrets,
              privateSecrets,
            );
            preparing = StorageService(
              secretStore: secrets,
              canonicalRootResolver: () async => shared.root,
              nativeMediaCrypto: nativeMediaCrypto,
              legacySourceRoot: source,
              legacyHistoricalRoots: [
                source,
                ...sources.where((r) => r.path != source.path),
              ],
              onMigrationProgress: onMigrationProgress,
              migrationPhaseObserver: migrationPhaseObserver,
              capturePreparationFailures: capturePreparationFailures,
            );
            await preparing!.init();
            await _promote(
              context,
              privateSecrets,
              shared.secrets,
              required: const {},
              optional: {
                for (final id in preparing!.getContacts().keys)
                  'peerlink.peer_identity.v1.$id',
              },
            );
            final key = await shared.secrets.read(CanonicalDatabase.keyName);
            if (key == null) {
              throw StateError('Canonical database key is unavailable');
            }
            await context.trace(
              DiagnosticEventCode.storageIntegrity,
              DiagnosticComponent.storage,
              DiagnosticStage.validation,
              () async {
                await _verifyShared(shared, key, nativeMediaCrypto);
                await checkpoint?.call('before_shared_readiness');
                await ownerFor(shared, key).completeDirectSharedRoot();
                await checkpoint?.call('shared_ready');
              },
              checkpoint: DiagnosticCheckpoint.storageReadiness,
              captureFailure: capturePreparationFailures,
            );
          };
          try {
            // Native root is Class C and EX-leased. Diagnostics may write only
            // their own files here; no DB/key readiness is granted by binding.
            await shared.verifyProtection();
            await AppFileLogger.instance.bindSharedRoot(shared.root);
            context.event(
              DiagnosticEventCode.storageAdmission,
              DiagnosticComponent.storage,
              DiagnosticStage.admission,
              DiagnosticResult.start,
            );
            // Direct migration has no private canonical writers. Its existing
            // writer lock belongs to the destination, outside legacy cleanup.
            final hasPrivateDatabase = await File(
              '${privateRoot.path}/${CanonicalDatabase.relativePath}',
            ).exists();
            if (hasPrivateDatabase && !allowPrivateRelocation) {
              throw CanonicalRelocationFailure(
                DiagnosticReason.migrationDeferred,
              );
            }
            String? relocation;
            if (!hasPrivateDatabase &&
                await File(
                  '${shared.root.path}/${CanonicalDatabase.relativePath}',
                ).exists()) {
              final key = await shared.secrets.read(CanonicalDatabase.keyName);
              if (key == null) {
                throw StateError('Canonical database key is unavailable');
              }
              relocation = ownerFor(shared, key).sharedRelocationPhase();
            }
            await ApplicationPersistence.initialize(
              directory:
                  hasPrivateDatabase ||
                      relocation != null && relocation != 'complete'
                  ? mutationRoot
                  : Directory('${shared.root.path}/secure_storage'),
            );
            await ApplicationPersistence.withMutationLock(
              'canonical_storage_v2',
              () async {
                final privateFile = File(
                  '${privateRoot.path}/${CanonicalDatabase.relativePath}',
                );
                final sharedFile = File(
                  '${shared.root.path}/${CanonicalDatabase.relativePath}',
                );
                // Orphan WAL/staging/certificates are not a fresh installation.
                for (final root in [privateRoot, shared.root]) {
                  if (!await File(
                    '${root.path}/${CanonicalDatabase.relativePath}',
                  ).exists()) {
                    for (final suffix in ['-wal', '-shm', '-journal']) {
                      if (await File(
                        '${root.path}/${CanonicalDatabase.relativePath}$suffix',
                      ).exists()) {
                        throw StateError(
                          'Inconsistent canonical storage state',
                        );
                      }
                    }
                    for (final marker in [
                      CanonicalDatabase.readinessMarker,
                      CanonicalStorageMigration.nativeReadinessPath,
                      CanonicalSharedRelocation.sharedReadyPath,
                    ]) {
                      if (await File('${root.path}/$marker').exists()) {
                        throw StateError(
                          'Inconsistent canonical storage state',
                        );
                      }
                    }
                  }
                }
                final hasPrivate = await privateFile.exists();
                final hasShared = await sharedFile.exists();
                if (!hasPrivate &&
                    await File('${privateFile.path}.stage').exists()) {
                  throw StateError(
                    'Private migration requires explicit recovery',
                  );
                }
                if (hasPrivate) {
                  // This route never initializes/imports the private profile.
                  final key = await privateSecrets.read(
                    CanonicalDatabase.keyName,
                  );
                  if (key == null) {
                    throw StateError('Canonical database key is unavailable');
                  }
                  final owner = CanonicalStorageMigration(
                    root: privateRoot,
                    key: key,
                    secrets: privateSecrets,
                    historicalRoots: const [],
                    diagnosticContext: context,
                  );
                  owner.requireComplete();
                  await _promote(
                    context,
                    privateSecrets,
                    shared.secrets,
                    required: SharedSecretPromotion.profileKeys,
                    optional: await _peerItems(privateRoot, key),
                  );
                  if (hasShared &&
                      ownerFor(shared, key).sharedRelocationPhase() == null) {
                    throw StateError('Conflicting canonical roots');
                  }
                  _route(context, DiagnosticCheckpoint.privateCanonical);
                  await owner.relocateToSharedRoot(
                    destination: shared.root,
                    prepareProtectedDestination: (_) =>
                        shared.verifyProtection(),
                    verifyDestination: (_) =>
                        _verifyShared(shared, key, nativeMediaCrypto),
                    checkpoint: checkpoint ?? (_) async {},
                  );
                } else if (hasShared) {
                  final key = await shared.secrets.read(
                    CanonicalDatabase.keyName,
                  );
                  if (key == null) {
                    throw StateError('Canonical database key is unavailable');
                  }
                  final owner = ownerFor(shared, key);
                  final relocation = owner.sharedRelocationPhase();
                  if (relocation != null && relocation != 'complete') {
                    _route(context, DiagnosticCheckpoint.partialRelocation);
                    // Source DB may already have been unlinked after promotion.
                    await CanonicalStorageMigration(
                      root: privateRoot,
                      key: key,
                      secrets: privateSecrets,
                      historicalRoots: const [],
                      diagnosticContext: context,
                    ).relocateToSharedRoot(
                      destination: shared.root,
                      prepareProtectedDestination: (_) =>
                          shared.verifyProtection(),
                      verifyDestination: (_) =>
                          _verifyShared(shared, key, nativeMediaCrypto),
                      checkpoint: checkpoint ?? (_) async {},
                    );
                  } else if (relocation == 'complete') {
                    _route(context, DiagnosticCheckpoint.sharedCanonical);
                    owner.requireSharedComplete();
                    // Repair only derived markers after authenticated admission.
                    await owner.completeDirectSharedRoot();
                  } else {
                    _route(context, DiagnosticCheckpoint.partialMigration);
                    await prepareDirect();
                  }
                } else {
                  await prepareDirect();
                }
              },
            );
          } catch (error) {
            context.event(
              DiagnosticEventCode.storageAdmission,
              DiagnosticComponent.storage,
              DiagnosticStage.admission,
              DiagnosticResult.failed,
              reason: classifyDiagnosticError(error),
            );
            rethrow;
          } finally {
            await context.trace<void>(
              DiagnosticEventCode.storageAdmission,
              DiagnosticComponent.storage,
              DiagnosticStage.cleanup,
              () async {
                try {
                  await preparing?.dispose();
                } finally {
                  await ApplicationPersistence.close(directory: mutationRoot);
                  await ApplicationPersistence.close(
                    directory: Directory('${shared.root.path}/secure_storage'),
                  );
                  await AppFileLogger.instance.unbindSharedRoot(shared.root);
                  await shared.release();
                }
              },
              checkpoint: DiagnosticCheckpoint.storagePreparationCleanup,
              captureFailure: capturePreparationFailures,
            );
          }
          return openExisting(
            access: access,
            nativeMediaCrypto: nativeMediaCrypto,
          );
        },
      ),
    );
  }

  static CanonicalStorageMigration ownerFor(
    SharedStorageHandle shared,
    String key,
  ) => CanonicalStorageMigration(
    root: shared.root,
    key: key,
    secrets: shared.secrets,
    historicalRoots: const [],
  );

  static void _route(DiagnosticContext context, DiagnosticCheckpoint route) =>
      context.event(
        DiagnosticEventCode.storageRoot,
        DiagnosticComponent.storage,
        DiagnosticStage.root,
        DiagnosticResult.success,
        checkpoint: route,
      );

  static Future<void> _promote(
    DiagnosticContext context,
    SecretStore source,
    SecretStore destination, {
    required Set<String> required,
    required Set<String> optional,
    bool sourceItemsOnly = false,
  }) async {
    if (required.isEmpty && optional.isEmpty) return;
    await context.trace(
      DiagnosticEventCode.storageKey,
      DiagnosticComponent.storage,
      DiagnosticStage.keychain,
      () async {
        final selected = sourceItemsOnly
            ? <String>{
                for (final item in optional)
                  if (await source.read(item) != null) item,
              }
            : optional;
        if (required.isEmpty && selected.isEmpty) return;
        await SharedSecretPromotion(
          source: source,
          destination: destination,
        ).promote(requiredKeys: required, optionalKeys: selected);
      },
      classify: (_) => DiagnosticReason.keychainUnavailable,
    );
  }

  static Future<Set<String>> _peerItems(Directory root, String key) async {
    final state = CanonicalApplicationState();
    try {
      await state.openCanonical(
        legacyDirectory: Directory('${root.path}/secure_storage'),
        databasePath: '${root.path}/${CanonicalDatabase.relativePath}',
        encryptionKey: key,
        foreground: false,
      );
      final raw = await state.readBox('peerlink.contacts');
      return {
        if (raw != null)
          for (final id in (jsonDecode(raw) as Map).keys)
            'peerlink.peer_identity.v1.$id',
      };
    } finally {
      state.close();
    }
  }

  static Future<void> _verifyShared(
    SharedStorageHandle shared,
    String key,
    bool nativeCrypto,
  ) async {
    ownerFor(shared, key).requireComplete();
    await CanonicalGroupKeyStore(
      '${shared.root.path}/${CanonicalDatabase.relativePath}',
      key,
    ).requireComplete();
    await shared.verifyProtection();
    final media = CanonicalMediaStore(
      root: shared.root,
      databasePath: '${shared.root.path}/${CanonicalDatabase.relativePath}',
      databaseKey: key,
      secrets: shared.secrets,
      nativeCrypto: nativeCrypto,
    );
    try {
      await media.verifyRelocatedContents();
    } finally {
      await media.dispose();
    }
  }

  /// Ready foreground/background Runner graph retains SH until storage dispose.
  static Future<StorageService> openExisting({
    required SharedStorageAccess access,
    bool nativeMediaCrypto = true,
    bool requireProfile = false,
  }) async {
    final shared = await access.acquire(requireReady: true);
    try {
      final key = await shared.secrets.read(CanonicalDatabase.keyName);
      if (!shared.nativeReady || key == null) {
        throw StateError('Shared database key unavailable');
      }
      ownerFor(shared, key).requireSharedComplete();
      await AppFileLogger.instance.bindSharedRoot(shared.root);
      if (requireProfile) {
        await AppFileLogger.context.trace(
          DiagnosticEventCode.storageKey,
          DiagnosticComponent.storage,
          DiagnosticStage.keychain,
          () async {
            for (final item in SharedSecretPromotion.profileKeys) {
              final value = await shared.secrets.read(item);
              if (value == null || value.isEmpty) {
                throw StateError('Existing shared profile unavailable');
              }
            }
          },
          classify: (_) => DiagnosticReason.keychainUnavailable,
        );
      }
      return StorageService(
        secretStore: shared.secrets,
        canonicalRootResolver: () async => shared.root,
        nativeMediaCrypto: nativeMediaCrypto,
        promoteLegacyGroupKeys: false,
        releaseRoot: () async {
          await AppFileLogger.instance.unbindSharedRoot(shared.root);
          await shared.release();
        },
      );
    } catch (_) {
      await AppFileLogger.instance.unbindSharedRoot(shared.root);
      await shared.release();
      rethrow;
    }
  }

  /// Foreground only. Bootstrap must stop and await every private consumer
  /// (including media/GC/log writers) before this relocation is admitted.
  static Future<void> relocate({
    required SharedStorageAccess access,
    required Directory privateRoot,
    required SecretStore privateSecrets,
    required Future<void> Function() quiesce,
    required Future<void> Function(String) checkpoint,
    Set<String> peerSecretKeys = const {},
    bool nativeMediaCrypto = true,
  }) async {
    final shared = await access.acquire(requireReady: false);
    Directory? mutationRoot;
    try {
      await quiesce();
      final sourceExists = await File(
        '${privateRoot.path}/${CanonicalDatabase.relativePath}',
      ).exists();
      mutationRoot = Directory(
        '${(sourceExists ? privateRoot : shared.root).path}/secure_storage',
      );
      await ApplicationPersistence.initialize(directory: mutationRoot);
      if (sourceExists) {
        if (peerSecretKeys.any(
          (key) => !key.startsWith('peerlink.peer_identity.v1.'),
        )) {
          throw ArgumentError('Invalid peer trust item manifest');
        }
        await SharedSecretPromotion(
          source: privateSecrets,
          destination: shared.secrets,
        ).promote(
          requiredKeys: SharedSecretPromotion.profileKeys,
          optionalKeys: peerSecretKeys,
        );
      }
      final key = await shared.secrets.read(CanonicalDatabase.keyName);
      if (key == null) throw StateError('Shared database key unavailable');
      Future<void> verify(Directory root) async {
        final migration = CanonicalStorageMigration(
          root: root,
          key: key,
          secrets: shared.secrets,
          historicalRoots: const [],
        );
        migration.requireComplete();
        await CanonicalGroupKeyStore(
          '${root.path}/${CanonicalDatabase.relativePath}',
          key,
        ).requireComplete();
        await shared.verifyProtection();
        final media = CanonicalMediaStore(
          root: root,
          databasePath: '${root.path}/${CanonicalDatabase.relativePath}',
          databaseKey: key,
          secrets: shared.secrets,
          nativeCrypto: nativeMediaCrypto,
        );
        try {
          await media.verifyRelocatedContents();
        } finally {
          await media.dispose();
        }
      }

      if (sourceExists) {
        await CanonicalStorageMigration(
          root: privateRoot,
          key: key,
          secrets: privateSecrets,
          historicalRoots: const [],
        ).relocateToSharedRoot(
          destination: shared.root,
          prepareProtectedDestination: (_) => shared.verifyProtection(),
          verifyDestination: verify,
          checkpoint: checkpoint,
        );
      } else {
        CanonicalStorageMigration(
          root: shared.root,
          key: key,
          secrets: shared.secrets,
          historicalRoots: const [],
        ).requireSharedComplete();
        await verify(shared.root);
      }
    } finally {
      try {
        if (mutationRoot != null) {
          await ApplicationPersistence.close(directory: mutationRoot);
        }
      } finally {
        await shared.release();
      }
    }
  }

  /// Session lifetime includes the caller's awaited bounded pipeline and all
  /// storage disposal. Missing readiness/keys never reaches the callback/network.
  static Future<T> withInbound<T>({
    required SharedStorageAccess access,
    required Future<T> Function(SharedInboundStorage) run,
    required List<String> settingsKeys,
    List<String> contactPeerIds = const [],
    List<String> groupIds = const [],
    bool media = false,
    void Function()? checkAdmission,
    Future<Directory> Function()? prepareMediaTemporary,
  }) async {
    checkAdmission?.call();
    final shared = await access.acquire(requireReady: true);
    StorageService? storage;
    try {
      checkAdmission?.call();
      if (!shared.nativeReady) {
        throw StateError('Shared native admission unavailable');
      }
      String? databaseKey;
      for (final key in SharedSecretPromotion.profileKeys) {
        checkAdmission?.call();
        String? value;
        try {
          value = await shared.secrets.read(key);
        } catch (_) {
          throw const SharedProtectedStateUnavailable();
        }
        checkAdmission?.call();
        if (value == null || value.isEmpty) {
          throw const SharedProtectedStateUnavailable();
        }
        if (key == CanonicalDatabase.keyName) databaseKey = value;
      }
      final key = databaseKey;
      if (key == null) throw const SharedProtectedStateUnavailable();
      checkAdmission?.call();
      CanonicalStorageMigration(
        root: shared.root,
        key: key,
        secrets: shared.secrets,
        historicalRoots: const [],
      ).requireSharedComplete();
      checkAdmission?.call();
      storage = StorageService(
        secretStore: shared.secrets,
        canonicalRootResolver: () async => shared.root,
        prepareMediaTemporary: prepareMediaTemporary,
      );
      await storage.initBoundedInbound(
        settingsKeys: settingsKeys,
        contactPeerIds: contactPeerIds,
        groupIds: groupIds,
        media: media,
      );
      checkAdmission?.call();
      final identity = IdentityService(
        keyStore: ExistingIdentityKeyStore(shared.secrets),
      );
      await identity.initialize();
      checkAdmission?.call();
      final sessions = SessionManager(
        identity: identity,
        crypto: SessionCrypto(),
        signatures: SignatureService(),
        peerIdentityStore: SecurePeerIdentityStore(secrets: shared.secrets),
      );
      return await run(SharedInboundStorage(storage, identity, sessions));
    } finally {
      try {
        await storage?.dispose();
      } finally {
        await shared.release();
      }
    }
  }
}

/// Temporary legacy aliases remain with their existing migration/group owner.
/// Canonical keys/identity never fall back to private Keychain after promotion.
class _ForegroundMigrationSecrets implements SecretStore {
  const _ForegroundMigrationSecrets(this.shared, this.legacy);
  final SecretStore shared;
  final SecretStore legacy;
  bool _legacy(String key) =>
      CanonicalStorageMigration.mutableKeys.contains(key) ||
      GroupKeyPromotion.aliases.contains(key);
  @override
  Future<String?> read(String key) =>
      (_legacy(key) ? legacy : shared).read(key);
  @override
  Future<void> write(String key, String value) =>
      (_legacy(key) ? legacy : shared).write(key, value);
  @override
  Future<void> delete(String key) =>
      (_legacy(key) ? legacy : shared).delete(key);
}
