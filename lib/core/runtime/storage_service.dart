// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'app_file_logger.dart';
import 'structured_diagnostic.dart';
import '../../features/media/application/local_media_access.dart';
import '../../features/media/application/bounded_media_storage.dart';
import '../../features/media/application/media_picker_access.dart';
import '../../features/media/infrastructure/canonical_media_store.dart';

import 'package:flutter/foundation.dart';

import 'app_storage_stats.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'application_persistence.dart';
import 'canonical_database.dart';
import 'canonical_group_key_store.dart';
import 'group_key_promotion.dart';
import 'canonical_storage_migration.dart';
import 'storage_migration_progress.dart';
import 'storage_service_media.dart';
import 'storage_service_migrations.dart';
import 'storage_service_paths.dart';
import 'media_path_codec.dart';
import 'startup_diagnostics.dart';
import '../security/secret_store.dart';
import '../security/legacy_secret_migration.dart';
import '../security/secret_state_box.dart';
import '../security/group_key_delivery.dart';

@visibleForTesting
class StorageMaintenanceMetrics {
  int canonicalInventoryRuns = 0;
  int canonicalMediaMigrationRuns = 0;
  int legacyBoxImportRuns = 0;
  int legacyMigrationRuns = 0;
  int groupMigrationRuns = 0;
  int summaryRepairRuns = 0;
  int mediaPruneRuns = 0;
}

/// Архитектура хранения:
/// - Platform SecretStore: security keys only
/// - SQLCipher/Drift: chat summaries, messages, delivered-envelope ledger
/// - Canonical SQLite nodes: settings, contacts, calls, group metadata
/// - Media: opaque AEAD objects; references/metadata in canonical SQLCipher
class StorageService
    implements
        LocalMediaAccess,
        ManagedMediaTemporaryAccess,
        PickedMediaImport,
        SharedMediaAccess {
  static const contactsBox = 'contacts';
  static const settingsBox = 'settings';
  static const callsBox = 'calls';
  static const groupMetaBox = 'group_meta';
  static const groupKeysBox = 'group_keys';
  static const _legacyChatsStorageKey = 'peerlink.chats';
  static const _chatPageSize = 30;
  static const _legacyGroupMetaSettingsKey = 'peerlink.group_meta.v1';
  static const _legacyGroupKeysSettingsKey = 'peerlink.group_keys.v1';
  static const _legacyGroupKeyVersionsSettingsKey =
      'peerlink.group_key_versions.v1';
  static const _groupKeyStoragePrefix = 'peerlink.group_key.v2.';
  static const _groupKeyVersionStoragePrefix = 'peerlink.group_key_version.v2.';
  static const _groupMetaStateKey = 'state.v1';
  static const _maintenanceVersionKey = 'peerlink.storage_maintenance.version';
  static const _maintenanceVersion = '1';
  static const _deliveredEnvelopeLedgerKey = 'reliable.delivered_envelopes.v1';

  StorageService({
    this.secretStore = const PlatformSecretStore(),
    this.prepareMediaTemporary,
    StorageMaintenanceMetrics? maintenanceMetrics,
    @visibleForTesting Future<Directory> Function()? rootDirectoryResolver,
    Future<Directory> Function()? canonicalRootResolver,
    this.legacySourceRoot,
    this.legacyHistoricalRoots,
    this.releaseRoot,
    this.nativeMediaCrypto,
    this.promoteLegacyGroupKeys = true,
    this.migrationPhaseObserver,
    this.onMigrationProgress,
    this.capturePreparationFailures = false,
  }) : _maintenanceMetrics = maintenanceMetrics,
       _rootDirectoryResolver = rootDirectoryResolver,
       _canonicalRootResolver = canonicalRootResolver,
       assert(rootDirectoryResolver == null || canonicalRootResolver == null);

  final void Function(String)? migrationPhaseObserver;
  final void Function(StorageMigrationProgress)? onMigrationProgress;

  /// Publication's already-capturing legacy admission opts into precise support
  /// details. Other callers retain their original exception contracts.
  final bool capturePreparationFailures;
  final StorageMaintenanceMetrics? _maintenanceMetrics;
  final SecretStore secretStore;

  /// Foreground composition supplies the original private sources when the
  /// canonical destination is an App Group. Never copies plaintext into it.
  final Directory? legacySourceRoot;
  final List<Directory>? legacyHistoricalRoots;
  final Future<void> Function()? releaseRoot;
  final bool? nativeMediaCrypto;

  /// Shared composition finishes compatibility promotion before handing a
  /// ready store to consumers. Ready consumers must only open SQLCipher keys,
  /// never inspect deprecated Keychain aliases denied by the native bridge.
  final bool promoteLegacyGroupKeys;
  bool _rootReleased = false;

  List<Directory> _historicalRoots(Directory root) =>
      legacyHistoricalRoots ?? StorageServicePaths.historicalStorageRoots(root);

  /// Platform composition may supply an isolated, already protected temporary
  /// base. Canonical media retains lease, recovery and cleanup ownership.
  final Future<Directory> Function()? prepareMediaTemporary;
  final CanonicalApplicationState _applicationState =
      CanonicalApplicationState();
  final Future<Directory> Function()? _rootDirectoryResolver;
  // Platform/bootstrap supplies a lifetime-leased authoritative root. Unlike
  // test fixtures this preserves native media crypto on supported platforms.
  final Future<Directory> Function()? _canonicalRootResolver;

  CanonicalMediaStore? _canonicalMedia;
  CanonicalGroupKeyStore? _groupKeyHistory;
  CanonicalStorageMigration? _canonicalMigration;
  bool _plaintextFixture = false;
  bool _initialized = false;
  bool _privateStorageReady = false;
  bool _boundedInbound = false;

  /// Infrastructure adapters borrow a query-only transaction after admission.
  Future<T> readCanonicalSnapshot<T>(T Function(sqlite.Database) read) =>
      _applicationState.readSnapshot(read);
  bool _migrationUiActive = false;
  Future<void>? _initializationFuture;
  final Map<String, Map<String, dynamic>> _boxes = {
    contactsBox: <String, dynamic>{},
    settingsBox: <String, dynamic>{},
    callsBox: <String, dynamic>{},
    groupMetaBox: <String, dynamic>{},
    groupKeysBox: <String, dynamic>{},
  };

  Directory? _mediaDirectory;
  Directory? _rootDirectory;
  Directory? _databaseDirectory;
  Directory? _secureDirectory;

  StorageServiceMigrations get _migrations => StorageServiceMigrations(
    boxes: _boxes,
    contactsBoxName: contactsBox,
    settingsBoxName: settingsBox,
    groupMetaBoxName: groupMetaBox,
    groupKeysBoxName: groupKeysBox,
    legacyChatsStorageKey: _legacyChatsStorageKey,
    chatPageSize: _chatPageSize,
    legacyGroupMetaSettingsKey: _legacyGroupMetaSettingsKey,
    legacyGroupKeysSettingsKey: _legacyGroupKeysSettingsKey,
    legacyGroupKeyVersionsSettingsKey: _legacyGroupKeyVersionsSettingsKey,
    groupKeyStoragePrefix: _groupKeyStoragePrefix,
    groupKeyVersionStoragePrefix: _groupKeyVersionStoragePrefix,
    migrateGroupKeys: _plaintextFixture,
    groupMetaStateKey: _groupMetaStateKey,
    boxKeyFor: _boxKey,
    readBox: _readBox,
    readLegacyBox: secretStore.read,
    deleteBox: _deleteBox,
    deleteLegacyBox: _deleteLegacyBox,
    persistBox: _persist,
    getChatSummary: _getChatSummary,
    loadAllChatSummaries: _loadAllChatSummaries,
    saveChatSummaryMap: _saveChatSummaryMap,
    loadConversationHeads: () => ChatDatabaseService.runWithRecovery(
      (db) => db.getConversationHeadsAsJson(),
      operation: 'conversationHeads',
    ),
    readChatMessages: _readChatMessages,
    writeChatMessages: _writeChatMessages,
  );

  StorageServiceMedia get _mediaStore {
    _requireReady();
    if (!_plaintextFixture && _canonicalMedia == null) {
      throw StateError('Canonical media storage unavailable');
    }
    return StorageServiceMedia(
      mediaDirectory: _mediaDirectory,
      canonical: _canonicalMedia,
      loadAllChatSummaries: _loadAllChatSummaries,
      readChatMessages: _readChatMessages,
      writeChatMessages: _writeChatMessages,
      saveChatSummaryMap: _saveChatSummaryMap,
    );
  }

  Future<void> _withStorageGate(
    bool foreground,
    Future<void> Function() action,
  ) => AppFileLogger.context.trace(
    DiagnosticEventCode.storageAdmission,
    DiagnosticComponent.storage,
    DiagnosticStage.admission,
    () => _withStorageGateImpl(foreground, action),
  );

  Future<void> _withStorageGateImpl(
    bool foreground,
    Future<void> Function() action,
  ) async {
    if (_plaintextFixture) {
      await action();
      return;
    }
    final root = await AppFileLogger.context.trace(
      DiagnosticEventCode.storageRoot,
      DiagnosticComponent.storage,
      DiagnosticStage.root,
      () async =>
          _rootDirectory ??
          await (_canonicalRootResolver?.call() ??
              _rootDirectoryResolver?.call() ??
              StorageServicePaths.resolveRootDirectory(foreground: foreground)),
    );
    if (!foreground) {
      final readiness = File(
        '${root.path}/${CanonicalStorageMigration.nativeReadinessPath}',
      );
      if (!await readiness.exists() ||
          await readiness.length() != 8 ||
          await readiness.readAsString() != 'complete') {
        throw StateError('Canonical storage requires foreground readiness');
      }
    }
    await ApplicationPersistence.initialize(
      directory: Directory('${root.path}/secure_storage'),
    );
    await ApplicationPersistence.withMutationLock(
      'canonical_storage_v2',
      () async {
        await _ensureStorageOpen(
          engineRole: foreground ? 'foreground' : 'headless',
          createMediaDirectory: foreground,
          resolvedRoot: root,
        );
        await (_canonicalMigration?.diagnosticContext ?? AppFileLogger.context)
            .run(action);
      },
    );
  }

  Future<T> _preparationStep<T>(
    DiagnosticCheckpoint checkpoint,
    FutureOr<T> Function() operation,
  ) async {
    if (!capturePreparationFailures) return await operation();
    return (_canonicalMigration?.diagnosticContext ?? AppFileLogger.context)
        .trace(
          DiagnosticEventCode.migrationCheckpoint,
          DiagnosticComponent.storage,
          DiagnosticStage.checkpoint,
          operation,
          checkpoint: checkpoint,
          captureFailure: true,
        );
  }

  Future<void> init() {
    // Network/bootstrap consumers reuse this verified, lifetime-managed owner.
    // Reopening it must not revoke readiness underneath the live local UI.
    if (_privateStorageReady) return Future<void>.value();
    _privateStorageReady = false;
    return _withStorageGate(true, () async {
      final migration = _canonicalMigration;
      final completed = migration?.phase == 'complete';
      final resumeCleanup =
          migration != null &&
          ['canonical_promoted', 'legacy_cleanup'].contains(migration.phase);
      if (!resumeCleanup && !completed) {
        await _preparationStep(
          DiagnosticCheckpoint.storageChatOpen,
          () => migration?.quarantineMalformedMessageRows(),
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageSecrets,
          () => _migrateSecrets(foreground: true),
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageLegacyLoad,
          _migrations.loadFromFileStorage,
        );
        _maintenanceMetrics?.legacyBoxImportRuns += 1;
        await _preparationStep(
          DiagnosticCheckpoint.storageLegacyImport,
          _migrations.importLegacyBoxes,
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageLedgerImport,
          _migrateDeliveredEnvelopeLedger,
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageMaintenance,
          _runFullMaintenanceGate,
        );
        if (migration != null && migration.phase != 'complete') {
          final legacyChats = await _applicationState.readBox(
            _legacyChatsStorageKey,
          );
          if (legacyChats != null &&
              (jsonDecode(legacyChats) as Map).isNotEmpty) {
            throw StateError('Legacy history migration is incomplete');
          }
        }
      }
      if (completed) {
        await _preparationStep(
          DiagnosticCheckpoint.storageSecrets,
          () => _migrateSecrets(foreground: false, skipGroupKeys: true),
        );
      }
      if (!completed && !resumeCleanup) {
        await _preparationStep(
          DiagnosticCheckpoint.storageSourceValidation,
          () async => migration?.validateImportedSources(_applicationState),
        );
      }
      await _preparationStep(
        DiagnosticCheckpoint.storageMediaOpen,
        () => _openCanonicalMedia(
          foreground: !resumeCleanup && !completed,
          recoverRuntime: completed,
        ),
      );
      if (migration != null && migration.phase != 'complete') {
        _publishMigrationProgress(
          const StorageMigrationProgress(StorageMigrationStage.validation),
        );
        migrationPhaseObserver?.call('validation');
        final counts = await _preparationStep(
          DiagnosticCheckpoint.storageMediaValidation,
          _canonicalMedia!.validateMigration,
        );
        migration.recordMediaCounts(counts);
        if (counts.ambiguous != 0) {
          throw StateError('Ambiguous picker sources block canonical cleanup');
        }
        await _preparationStep(
          DiagnosticCheckpoint.storagePromotion,
          migration.validateAndPromote,
        );
        _publishMigrationProgress(
          const StorageMigrationProgress(StorageMigrationStage.cleanup),
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageMediaCleanup,
          _canonicalMedia!.finishMigrationCleanup,
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageLegacyCleanup,
          () => migration.cleanup(
            activeMediaRuntime: _canonicalMedia!.migrationTemporaryRuntime,
          ),
        );
      }
      await _preparationStep(
        DiagnosticCheckpoint.storageGroupKeys,
        () => _openGroupKeyHistory(foreground: true),
      );
      await _preparationStep(
        DiagnosticCheckpoint.storageLegacyLoad,
        _migrations.loadFromFileStorage,
      );
      await _preparationStep<void>(
        DiagnosticCheckpoint.storageReadiness,
        () async {
          migration?.requireComplete();
          await migration?.publishNativeReadiness();
        },
      );
    }).then((_) {
      _privateStorageReady = true;
      _publishMigrationProgress(
        const StorageMigrationProgress(StorageMigrationStage.complete),
      );
    });
  }

  void _publishMigrationProgress(StorageMigrationProgress progress) {
    if (_migrationUiActive) {
      final observed =
          _canonicalMigration?.checkpointProgress(progress) ?? progress;
      onMigrationProgress?.call(observed);
    }
  }

  /// Headless opens only the completed canonical graph; no migration/cleanup.
  Future<void> initLightweight() {
    if (_privateStorageReady) return Future<void>.value();
    return _withStorageGate(false, () async {
      _canonicalMigration?.requireComplete();
      await _migrateSecrets(foreground: false);
      await _openCanonicalMedia(foreground: false);
      await _migrations.loadFromFileStorage();
    }).then((_) {
      _privateStorageReady = true;
    });
  }

  /// Existing-only request projection. Caller selects capped local records;
  /// no legacy migration, box enumeration, history or filesystem inventory.
  /// Group keys select indexed canonical pairs; background never promotes.
  Future<void> initBoundedInbound({
    required List<String> settingsKeys,
    List<String> contactPeerIds = const [],
    List<String> groupIds = const [],
    bool media = false,
  }) async {
    if (_initialized ||
        settingsKeys.length > 16 ||
        contactPeerIds.length > 10 ||
        groupIds.length > 10) {
      throw StateError('Invalid bounded bootstrap scope');
    }
    _boundedInbound = true;
    await _withStorageGate(false, () async {
      _canonicalMigration!.requireComplete();
      for (final key in settingsKeys) {
        _boxes[settingsBox]![key] = await _applicationState.readPath(
          _boxKey(settingsBox),
          [key],
        );
      }
      for (final id in contactPeerIds) {
        _boxes[contactsBox]![id] = await _applicationState.readPath(
          _boxKey(contactsBox),
          [id],
        );
      }
      final metadata = <String, dynamic>{};
      for (final id in groupIds) {
        metadata[id] = await _applicationState.readPath(_boxKey(groupMetaBox), [
          _groupMetaStateKey,
          id,
        ]);
      }
      _boxes[groupMetaBox]![_groupMetaStateKey] = metadata;
      if (groupIds.isNotEmpty) {
        _boxes[groupKeysBox] = await _groupKeyHistory!.snapshot(
          groupIds: groupIds,
        );
      }
      if (media) await _openCanonicalMedia(foreground: false);
    });
    _privateStorageReady = true;
  }

  Future<void> _openGroupKeyHistory({required bool foreground}) async {
    if (_plaintextFixture || _groupKeyHistory != null) return;
    final key = await secretStore.read(CanonicalDatabase.keyName);
    if (key == null) {
      throw StateError('Canonical group key database unavailable');
    }
    final history = CanonicalGroupKeyStore(
      '${_databaseDirectory!.path}/peerlink.sqlite',
      key,
    );
    if (foreground && promoteLegacyGroupKeys) {
      await ApplicationPersistence.withMutationLock(
        'peerlink.group_keys',
        () async {
          final raw = await _applicationState.readBox(_boxKey(settingsBox));
          final settings = raw == null
              ? <String, dynamic>{}
              : jsonDecode(raw) as Map<String, dynamic>;
          var revoked = false;
          Future<void> revokeReadiness() async {
            if (revoked) return;
            final marker = File(
              '${_rootDirectory!.path}/${CanonicalStorageMigration.nativeReadinessPath}',
            );
            if (await marker.exists()) await marker.delete();
            await history.prepare();
            await history.checkpoint('pending');
            revoked = true;
          }

          // Direct known group-secret paths only; never inventory/reimport
          // already-complete chat/media roots or delete unrelated snapshots.
          final legacyFiles = <String, String>{};
          final roots = {
            _rootDirectory!.path,
            ..._historicalRoots(_rootDirectory!).map((root) => root.path),
          };
          for (final path in roots) {
            final file = File('$path/secure_storage/peerlink.group_keys.json');
            final type = await FileSystemEntity.type(
              file.path,
              followLinks: false,
            );
            if (type == FileSystemEntityType.notFound) continue;
            await revokeReadiness();
            if (type != FileSystemEntityType.file ||
                await FileSystemEntity.type(path, followLinks: false) !=
                    FileSystemEntityType.directory ||
                await FileSystemEntity.type(
                      '$path/secure_storage',
                      followLinks: false,
                    ) !=
                    FileSystemEntityType.directory) {
              throw StateError('Legacy group key source is not a regular file');
            }
            legacyFiles[file.path] = await file.readAsString();
          }
          await GroupKeyPromotion(
            history,
            secretStore,
            onPhase: migrationPhaseObserver,
          ).run(
            settings: settings,
            additionalAggregates: legacyFiles.values.toList(),
            revokeReadiness: revokeReadiness,
            cleanSettings: () async {
              if (settings.keys.any(
                (key) =>
                    key == GroupKeyPromotion.legacyKeys ||
                    key == GroupKeyPromotion.legacyVersions ||
                    key.startsWith(CanonicalGroupKeyStore.keyPrefix) ||
                    key.startsWith(CanonicalGroupKeyStore.versionPrefix),
              )) {
                await _applicationState.mutateBox(_boxKey(settingsBox), (box) {
                  bool groupSource(String key) =>
                      key == GroupKeyPromotion.legacyKeys ||
                      key == GroupKeyPromotion.legacyVersions ||
                      key.startsWith(CanonicalGroupKeyStore.keyPrefix) ||
                      key.startsWith(CanonicalGroupKeyStore.versionPrefix);
                  final expected = Map<String, dynamic>.fromEntries(
                    settings.entries.where((entry) => groupSource(entry.key)),
                  );
                  final current = Map<String, dynamic>.fromEntries(
                    box.entries.where((entry) => groupSource(entry.key)),
                  );
                  if (!CanonicalApplicationState.sameState(expected, current)) {
                    throw StateError('Legacy settings group keys changed');
                  }
                  box.remove(GroupKeyPromotion.legacyKeys);
                  box.remove(GroupKeyPromotion.legacyVersions);
                  box.removeWhere(
                    (key, _) =>
                        key.startsWith(CanonicalGroupKeyStore.keyPrefix) ||
                        key.startsWith(CanonicalGroupKeyStore.versionPrefix),
                  );
                });
              }
              for (final entry in legacyFiles.entries) {
                final legacyFile = File(entry.key);
                if (await FileSystemEntity.type(
                          legacyFile.path,
                          followLinks: false,
                        ) !=
                        FileSystemEntityType.file ||
                    await legacyFile.readAsString() != entry.value) {
                  throw StateError('Legacy group key file changed');
                }
                await legacyFile.delete();
              }
            },
          );
        },
      );
    }
    if (foreground && !promoteLegacyGroupKeys) {
      await ApplicationPersistence.withMutationLock(
        'canonical_storage_v2',
        history.prepare,
      );
    }
    await history.requireComplete();
    _groupKeyHistory = history;
  }

  Future<void> _openCanonicalMedia({
    required bool foreground,
    bool recoverRuntime = false,
  }) async {
    if (_plaintextFixture || _canonicalMedia != null) return;
    // ChatDatabaseService.initialize already forces schema readiness via
    // SELECT 1; no conversation scan is needed before opening media metadata.
    final key = await secretStore.read(CanonicalDatabase.keyName);
    if (key == null) throw StateError('Canonical database key unavailable');
    final media = CanonicalMediaStore(
      capturePreparationFailures: capturePreparationFailures,
      prepareTemporaryBase: prepareMediaTemporary,
      root: _rootDirectory!,
      databasePath: '${_databaseDirectory!.path}/peerlink.sqlite',
      databaseKey: key,
      nativeCrypto:
          nativeMediaCrypto ??
          (_rootDirectoryResolver == null &&
              (Platform.isAndroid || Platform.isIOS || Platform.isMacOS)),
      secrets: secretStore,
      deferMigrationCleanup: _canonicalMigration?.phase != 'complete',
      onMigrationProgress: _canonicalMigration?.phase != 'complete'
          ? _publishMigrationProgress
          : null,
      onMigrationCheckpoint: _canonicalMigration?.phase != 'complete'
          ? migrationPhaseObserver
          : null,
      historicalRoots: _historicalRoots(_rootDirectory!),
    );
    try {
      if (foreground) _maintenanceMetrics?.canonicalMediaMigrationRuns += 1;
      await media.initialize(
        foreground: foreground,
        recoverRuntime: recoverRuntime,
      );
      _canonicalMedia = media;
    } catch (_) {
      await media.dispose();
      rethrow;
    }
  }

  Future<void> cleanupPickedMedia() async {
    _requireReady();
    await _canonicalMedia?.cleanupPickedMedia();
  }

  Future<String?> findMediaThumbnail(String? sourcePath) async {
    _requireReady();
    return _canonicalMedia?.findThumbnail(sourcePath);
  }

  Future<void> linkMediaThumbnail(
    String sourcePath,
    String thumbnailPath,
  ) async {
    _requireReady();
    await _canonicalMedia?.linkThumbnail(sourcePath, thumbnailPath);
  }

  @override
  Future<String?> openMedia(String? path) async {
    _requireReady();
    final media = _canonicalMedia;
    if (media != null) return media.openMedia(path);
    if (path == null || path.isEmpty) return null;
    return await File(path).exists() ? path : null;
  }

  @override
  Future<LocalMediaLease?> acquireSharedMedia(String? path) {
    _requireReady();
    final owner = _canonicalMedia;
    return owner == null ? acquireMedia(path) : owner.acquireSharedMedia(path);
  }

  @override
  Future<LocalMediaLease> createWritableMedia({required String extension}) {
    _requireReady();
    final owner = _canonicalMedia;
    if (owner == null) throw StateError('Canonical media storage unavailable');
    return owner.createWritableMedia(extension: extension);
  }

  BoundedMediaStorage get boundedMedia {
    _requireReady();
    final owner = _canonicalMedia;
    if (owner == null) throw StateError('Canonical media storage unavailable');
    return owner;
  }

  @override
  Future<String> importPickedMedia(PickedMediaSource source, int maxBytes) {
    _requireReady();
    final owner = _canonicalMedia;
    if (owner == null) throw StateError('Canonical media storage unavailable');
    return owner.importPickedMedia(source, maxBytes);
  }

  @override
  Future<LocalMediaLease?> acquireMedia(String? path) async {
    _requireReady();
    if (_canonicalMedia != null) return _canonicalMedia!.acquireMedia(path);
    final readable = await openMedia(path);
    return readable == null ? null : LocalMediaLease(readable, () async {});
  }

  Future<Uint8List> readMediaBytes(String path, int maxBytes) {
    _requireReady();
    final owner = _canonicalMedia;
    if (owner == null) throw StateError('Canonical media storage unavailable');
    return owner.readMediaBytes(path, maxBytes);
  }

  Future<void> _ensureStorageOpen({
    bool createMediaDirectory = true,
    required String engineRole,
    Directory? resolvedRoot,
  }) async {
    if (_initialized) {
      if (createMediaDirectory) {
        await _mediaDirectory?.create(recursive: true);
      }
      return;
    }

    final currentInitialization = _initializationFuture;
    if (currentInitialization != null) {
      await currentInitialization;
      if (createMediaDirectory) {
        await _mediaDirectory?.create(recursive: true);
      }
      return;
    }

    _initializationFuture = () async {
      try {
        StartupDiagnostics.mark('storage:init:start', engineRole: engineRole);
        final root =
            resolvedRoot ??
            await (_canonicalRootResolver?.call() ??
                _rootDirectoryResolver?.call() ??
                StorageServicePaths.resolveRootDirectory(
                  foreground: engineRole == 'foreground',
                ));
        final databaseDirectory = Directory('${root.path}/database');
        final secureDirectory = Directory('${root.path}/secure_storage');
        _mediaDirectory = Directory('${root.path}/media');
        _rootDirectory = root;
        _databaseDirectory = databaseDirectory;
        _secureDirectory = secureDirectory;

        await databaseDirectory.create(recursive: true);
        await secureDirectory.create(recursive: true);
        if (createMediaDirectory) {
          await _mediaDirectory!.create(recursive: true);
        }

        await ApplicationPersistence.initialize(directory: secureDirectory);
        if (engineRole != 'foreground') {
          final readiness = File(
            '${root.path}/${CanonicalStorageMigration.nativeReadinessPath}',
          );
          if (!await readiness.exists() ||
              await readiness.readAsString() != 'complete') {
            throw StateError('Canonical storage requires foreground readiness');
          }
        }
        // Read the authoritative journal before any migration-capable open.
        final existingKey = await secretStore.read(CanonicalDatabase.keyName);
        final targetExists = await File(
          '${root.path}/${CanonicalDatabase.relativePath}',
        ).exists();
        if (targetExists && existingKey == null) {
          throw StateError('Canonical database key is unavailable');
        }
        CanonicalStorageMigration owner(String key) =>
            CanonicalStorageMigration(
              root: root,
              key: key,
              secrets: secretStore,
              historicalRoots: _historicalRoots(root),
              primaryLegacyRoot: legacySourceRoot,
              onPhase: migrationPhaseObserver,
              onProgress: _publishMigrationProgress,
            );
        final existing = existingKey != null && targetExists
            ? owner(existingKey)
            : null;
        final phase = existing?.phase ?? 'not_started';
        final completed = phase == 'complete';
        if (!completed && existing != null) {
          _canonicalMigration = existing;
          final restored = existing.restoreProgress();
          if (engineRole == 'foreground' && restored != null) {
            onMigrationProgress?.call(restored);
          }
        }
        // Reject background opens before physical preparation, media/identity
        // keys or feature graph creation. Only the journal's DB key is needed
        // to authenticate this decision under the shared process writer lease.
        if (engineRole != 'foreground' && !completed) {
          throw StateError('Canonical storage requires foreground migration');
        }
        if (completed) existing!.requireComplete();
        if (engineRole == 'foreground') {
          _migrationUiActive =
              phase != 'not_started' && !completed ||
              phase == 'not_started' &&
                  await CanonicalStorageMigration.hasLegacySources(
                    root: root,
                    historicalRoots: _historicalRoots(root),
                    secrets: secretStore,
                  );
          _publishMigrationProgress(
            StorageMigrationProgress(
              ['canonical_promoted', 'legacy_cleanup'].contains(phase)
                  ? StorageMigrationStage.cleanup
                  : StorageMigrationStage.analysis,
            ),
          );
        }
        final databaseKey = await _preparationStep(
          DiagnosticCheckpoint.storageDatabasePrepare,
          () => CanonicalDatabase.prepare(
            root: root,
            secrets: secretStore,
            foreground: engineRole == 'foreground' && !completed,
            legacyDatabasePath: legacySourceRoot == null
                ? null
                : '${legacySourceRoot!.path}/sqlite/peerlink_chat.sqlite',
            historicalDatabasePaths: [
              for (final source in _historicalRoots(root))
                '${source.path}/sqlite/peerlink_chat.sqlite',
              '${root.path}/sqlite/peerlink_chat.sqlite',
            ],
            deferCleanup: true,
          ),
        );
        _canonicalMigration = owner(databaseKey);
        if (engineRole == 'foreground' && !completed) {
          if (_canonicalMigration!.phase != 'complete') {
            migrationPhaseObserver?.call('database_prepared');
          }
          await _preparationStep(
            DiagnosticCheckpoint.storageSourceValidation,
            _canonicalMigration!.rebaseSources,
          );
          _maintenanceMetrics?.canonicalInventoryRuns += 1;
          await _preparationStep(
            DiagnosticCheckpoint.storageInventory,
            _canonicalMigration!.inventory,
          );
          await _preparationStep(
            DiagnosticCheckpoint.storageSourceValidation,
            () => _canonicalMigration!.validateImportedSources(null),
          );
          if (_canonicalMigration!.phase != 'complete') {
            _publishMigrationProgress(
              StorageMigrationProgress(
                [
                      'canonical_promoted',
                      'legacy_cleanup',
                    ].contains(_canonicalMigration!.phase)
                    ? StorageMigrationStage.cleanup
                    : StorageMigrationStage.transfer,
              ),
            );
          }
        } else {
          _canonicalMigration!.requireComplete();
        }
        StartupDiagnostics.mark('sqlite:open:start', engineRole: engineRole);
        await _preparationStep(
          DiagnosticCheckpoint.storageChatOpen,
          () => ChatDatabaseService.initialize(
            directory: databaseDirectory.path,
            encryptionKey: databaseKey,
          ),
        );
        StartupDiagnostics.mark('sqlite:open:done', engineRole: engineRole);
        StartupDiagnostics.mark(
          'secure_storage:init:start',
          engineRole: engineRole,
        );
        await _preparationStep(
          DiagnosticCheckpoint.storageApplicationOpen,
          () => _applicationState.openCanonical(
            legacyDirectory: Directory(
              '${(legacySourceRoot ?? root).path}/secure_storage',
            ),
            databasePath: '${databaseDirectory.path}/peerlink.sqlite',
            encryptionKey: databaseKey,
            foreground: engineRole == 'foreground' && !completed,
            deferCleanup: _canonicalMigration!.phase != 'complete',
          ),
        );
        if (engineRole != 'foreground') {
          await _openGroupKeyHistory(foreground: false);
        }
        StartupDiagnostics.mark(
          'secure_storage:init:done',
          engineRole: engineRole,
        );

        _initialized = true;
        StartupDiagnostics.mark('storage:init:done', engineRole: engineRole);
      } catch (_) {
        rethrow;
      } finally {
        _initializationFuture = null;
      }
    }();

    await _initializationFuture;
  }

  Future<void> _runFullMaintenanceGate() async {
    var version = await _applicationState.readBox(_maintenanceVersionKey);
    if (version == null) {
      version = await secretStore.read(_maintenanceVersionKey);
      if (version == _maintenanceVersion) {
        await _applicationState.writeBox(_maintenanceVersionKey, version!);
        if (await _applicationState.readBox(_maintenanceVersionKey) !=
            version) {
          throw StateError('Legacy maintenance marker validation failed');
        }
        await _deleteLegacyBox(_maintenanceVersionKey);
      }
    }
    if (version == _maintenanceVersion) {
      return;
    }

    _maintenanceMetrics?.legacyMigrationRuns += 1;
    await _migrations.migrateLegacyChatsToSqlite();
    _maintenanceMetrics?.groupMigrationRuns += 1;
    await _migrations.migrateLegacyGroupStorageFromSettings();
    _maintenanceMetrics?.summaryRepairRuns += 1;
    await _migrations.repairChatSummariesFromMessages();
    _maintenanceMetrics?.mediaPruneRuns += 1;
    // Production inline bytes are promoted by the canonical media migration
    // before any source removal. Plaintext fixtures retain legacy maintenance.
    if (_plaintextFixture) await _migrations.pruneLargeEmbeddedMedia();

    // The marker is committed only after every idempotent maintenance step
    // succeeds. An interrupted upgrade retries the controlled gate next time.
    await _applicationState.writeBox(
      _maintenanceVersionKey,
      _maintenanceVersion,
    );
  }

  @visibleForTesting
  Future<void> initForTesting({
    required Directory rootDirectory,
    bool runFullMaintenance = false,
  }) async {
    await resetForTesting();
    _plaintextFixture = true;

    final databaseDirectory = Directory('${rootDirectory.path}/sqlite');
    final secureDirectory = Directory('${rootDirectory.path}/secure_storage');
    _mediaDirectory = Directory('${rootDirectory.path}/media');
    _rootDirectory = rootDirectory;
    _databaseDirectory = databaseDirectory;
    _secureDirectory = secureDirectory;

    await databaseDirectory.create(recursive: true);
    await secureDirectory.create(recursive: true);
    await _mediaDirectory!.create(recursive: true);

    await ChatDatabaseService.initializePlaintextForTesting(
      directory: databaseDirectory.path,
    );
    await ApplicationPersistence.initialize(directory: secureDirectory);
    await _applicationState.openCanonical(
      legacyDirectory: secureDirectory,
      databasePath: '${databaseDirectory.path}/peerlink_chat.sqlite',
      encryptionKey: null,
      foreground: true,
    );

    _initialized = true;
    if (runFullMaintenance) {
      await _migrateSecrets(foreground: true);
      await _migrations.loadFromFileStorage();
      await _migrations.importLegacyBoxes();
      await _migrateDeliveredEnvelopeLedger();
      await _runFullMaintenanceGate();
    } else {
      await _migrations.loadFromFileStorage();
    }
    _privateStorageReady = true;
  }

  @visibleForTesting
  static Future<void> resetForTesting() async {
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
  }

  /// The composition/isolated headless owner calls this after its consumers
  /// finish, releasing the Drift worker and its key-bearing native connection.
  Future<void> dispose() async {
    await _initializationFuture;
    _privateStorageReady = false;
    await _canonicalMedia?.dispose();
    _canonicalMedia = null;
    _groupKeyHistory = null;
    _canonicalMigration = null;
    final databaseDirectory = _databaseDirectory;
    if (databaseDirectory != null) {
      await ChatDatabaseService.close(directory: databaseDirectory.path);
    }
    final secureDirectory = _secureDirectory;
    if (secureDirectory != null) {
      await ApplicationPersistence.close(directory: secureDirectory);
    }
    _applicationState.close();
    for (final box in _boxes.values) {
      box.clear();
    }
    _databaseDirectory = null;
    _secureDirectory = null;
    _mediaDirectory = null;
    _rootDirectory = null;
    _initialized = false;
    _boundedInbound = false;
    if (!_rootReleased && releaseRoot != null) {
      await releaseRoot!();
      _rootReleased = true;
    }
  }

  ApplicationStateBox getContacts() => ApplicationStateBox._(this, contactsBox);
  ApplicationStateBox getSettings() => ApplicationStateBox._(this, settingsBox);
  ApplicationStateBox getCalls() => ApplicationStateBox._(this, callsBox);
  ApplicationStateBox getGroupMeta() =>
      ApplicationStateBox._(this, groupMetaBox);
  SecretStateBox getGroupKeys() => _GroupSecretStateBox(this);

  Map<String, dynamic> _boxData(String boxName) {
    _requireReady();
    return _boxes.putIfAbsent(boxName, () => <String, dynamic>{});
  }

  void _requireReady() {
    if (!_privateStorageReady) {
      throw StateError('StorageService.init() must be called before access');
    }
  }

  String _boxKey(String boxName) => 'peerlink.$boxName';

  Future<void> _persist(String boxName) async {
    final data = _boxes.putIfAbsent(boxName, () => <String, dynamic>{});
    if (boxName == groupKeysBox) {
      if (_groupKeyHistory != null) {
        throw StateError('Aggregate group key persistence is retired');
      }
      await ApplicationPersistence.withMutationLock(_boxKey(boxName), () async {
        await secretStore.write(_boxKey(boxName), jsonEncode(data));
        if (await secretStore.read(_boxKey(boxName)) != jsonEncode(data)) {
          throw StateError('Group secret persistence validation failed');
        }
      });
      return;
    }
    await _applicationState.writeBox(_boxKey(boxName), jsonEncode(data));
  }

  Future<void> _migrateSecrets({
    required bool foreground,
    bool skipGroupKeys = false,
  }) => ApplicationPersistence.withMutationLock('secret_migration', () async {
    final directory = legacySourceRoot == null
        ? _secureDirectory!
        : Directory('${legacySourceRoot!.path}/secure_storage');
    if (legacySourceRoot != null && !await directory.exists()) return;
    await LegacySecretMigration(directory: directory, secrets: secretStore).run(
      foreground: foreground,
      skipGroupKeys: skipGroupKeys,
      deferCleanup:
          !_plaintextFixture && _canonicalMigration?.phase != 'complete',
      alreadyPromoted: _canonicalMigration?.secretWasPromoted,
      markPromoted: _canonicalMigration?.recordSecretPromotion,
    );
  });

  Future<String?> _readBox(String key) async {
    if (key != _boxKey(groupKeysBox)) {
      return _applicationState.readBox(key);
    }
    final history = _groupKeyHistory;
    if (history != null) return jsonEncode(await history.snapshot());
    final raw = await secretStore.read(key);
    if (raw != null) decodeSecretState(raw);
    return raw;
  }

  Future<void> _deleteBox(String key) => key == _boxKey(groupKeysBox)
      ? secretStore.delete(key)
      : _applicationState.deleteBox(key);

  Future<void> _deleteLegacyBox(String key) async {
    // The group box is now the platform secret destination, not an obsolete
    // mutable source. Deleting it here would erase freshly promoted keys.
    if (key == _boxKey(groupKeysBox)) return;
    final migration = _canonicalMigration;
    if (migration != null && migration.phase != 'complete') {
      await migration.deferPlatformCleanup(key);
    } else {
      await secretStore.delete(key);
    }
  }

  Future<void> _mutateBox(
    String boxName,
    void Function(Map<String, dynamic> box) mutate,
  ) async {
    if (_boundedInbound && boxName != groupKeysBox) {
      throw StateError('Aggregate mutation unavailable in bounded scope');
    }
    if (boxName == groupKeysBox) {
      final updated = await ApplicationPersistence.withMutationLock(
        _boxKey(boxName),
        () async {
          final raw = await secretStore.read(_boxKey(boxName));
          if (_boundedInbound && raw != null && raw.length > 64 * 1024) {
            throw StateError('Group secret exceeds bounded admission');
          }
          final box = raw == null
              ? <String, dynamic>{}
              : decodeSecretState(raw);
          mutate(box);
          await secretStore.write(_boxKey(boxName), jsonEncode(box));
          return box;
        },
      );
      _boxes[boxName] = updated;
      return;
    }
    final updated = await _applicationState.mutateBox(_boxKey(boxName), mutate);
    _boxes[boxName] = updated;
  }

  Future<List<Map<String, dynamic>>> _loadAllChatSummaries() async {
    return ChatDatabaseService.runWithRecovery(
      (database) => database.getAllChatSummariesAsJson(),
      operation: 'loadAllChatSummaries',
    );
  }

  Future<Map<String, dynamic>?> _getChatSummary(String peerId) async {
    return ChatDatabaseService.runWithRecovery(
      (database) => database.getChatSummaryAsJson(peerId),
      operation: 'getChatSummary($peerId)',
    );
  }

  Future<void> _saveChatSummaryMap(
    String peerId,
    Map<String, dynamic> json,
  ) async {
    await ChatDatabaseService.runWithRecovery(
      (database) => database.upsertChatSummary(peerId, json),
      operation: 'saveChatSummaryMap($peerId)',
    );
  }

  Future<void> _migrateDeliveredEnvelopeLedger() async {
    final settings = _boxes[settingsBox];
    final raw = settings?[_deliveredEnvelopeLedgerKey];
    if (raw is! List) {
      return;
    }
    final envelopeIds = raw
        .whereType<String>()
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    await ChatDatabaseService.runWithRecovery(
      (database) => database.markDeliveredEnvelopes(envelopeIds),
      operation: 'migrateDeliveredEnvelopeLedger',
    );
    await _mutateBox(
      settingsBox,
      (settings) => settings.remove(_deliveredEnvelopeLedgerKey),
    );
  }

  Future<void> _writeChatMessages(
    String peerId,
    List<Map<String, dynamic>> messages,
  ) async {
    final normalized = messages
        .map(
          (message) => _normalizeMessageForStorage(
            peerId,
            Map<String, dynamic>.from(message),
          ),
        )
        .toList(growable: false);
    await ChatDatabaseService.runWithRecovery(
      (database) => database.replaceMessages(peerId, normalized),
      operation: 'writeChatMessages($peerId)',
    );
  }

  Future<List<Map<String, dynamic>>> _readChatMessages(String peerId) async {
    return ChatDatabaseService.runWithRecovery(
      (database) => database.getMessagesAsJson(peerId),
      operation: 'readChatMessages($peerId)',
    );
  }

  Future<void> deleteChatMessages(String peerId) async {
    _requireReady();
    await ChatDatabaseService.runWithRecovery(
      (database) => database.deleteMessages(peerId),
      operation: 'deleteChatMessages($peerId)',
    );
  }

  Map<String, dynamic> _normalizeMessageForStorage(
    String peerId,
    Map<String, dynamic> message,
  ) {
    final normalized = Map<String, dynamic>.from(message);
    normalized['peerId'] = normalized['peerId'] ?? peerId;
    if (_plaintextFixture || _canonicalMedia != null) {
      normalized['fileDataBase64'] = null;
    }

    return normalized;
  }

  MediaPathCodec get mediaPaths {
    _requireReady();
    final directory = _mediaDirectory;
    if (directory == null) throw StateError('Media storage is not initialized');
    return MediaPathCodec(
      directory.path,
      legacyLookup: _canonicalMedia?.resolveLegacyPath,
    );
  }

  Future<String> saveMediaBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required List<int> bytes,
  }) async {
    return _mediaStore.saveBytes(
      peerId: peerId,
      messageId: messageId,
      fileName: fileName,
      bytes: bytes,
    );
  }

  Future<String> saveMediaFile({
    required String peerId,
    required String messageId,
    required String fileName,
    required String sourcePath,
  }) async {
    return _mediaStore.saveFile(
      peerId: peerId,
      messageId: messageId,
      fileName: fileName,
      sourcePath: sourcePath,
    );
  }

  Future<void> deleteMediaFile(
    String? path, {
    String? peerId,
    String? messageId,
  }) async {
    await _mediaStore.deleteFile(path, peerId: peerId, messageId: messageId);
  }

  Future<void> deletePeerMediaDirectory(String peerId) async {
    await _mediaStore.deletePeerDirectory(peerId);
  }

  bool isManagedMediaPath(String? path) {
    return _mediaStore.isManagedPath(path);
  }

  Future<AppStorageBreakdown> computeAppStorageBreakdown() async {
    await init();
    final rootDirectory = _rootDirectory;
    final databaseDirectory = _databaseDirectory;
    final secureDirectory = _secureDirectory;
    final mediaDirectory = _mediaDirectory;
    final logsDirectory = rootDirectory == null
        ? null
        : Directory('${rootDirectory.path}/logs');

    final sizes = await Future.wait<int>([
      _mediaStore.directorySize(mediaDirectory),
      _mediaStore.directorySize(databaseDirectory),
      _mediaStore.directorySize(logsDirectory),
      _mediaStore.directorySize(secureDirectory),
    ]);

    return AppStorageBreakdown(
      mediaFilesBytes: sizes[0],
      messagesDatabaseBytes: sizes[1],
      logsBytes: sizes[2],
      settingsAndServiceDataBytes: sizes[3],
    );
  }

  Future<void> clearManagedMediaStorage() async {
    await init();
    await _mediaStore.clearManagedStorage();
  }

  Future<void> clearMessagesDatabase() async {
    await init();
    await ChatDatabaseService.runWithRecovery(
      (database) => database.deleteAllData(),
      operation: 'clearMessagesDatabase',
    );
  }

  Future<void> clearSettingsAndServiceData() async {
    await init();
    final boxNames = List<String>.from(_boxes.keys);
    for (final boxName in boxNames) {
      _boxes[boxName] = <String, dynamic>{};
      await _deleteBox(_boxKey(boxName));
      await _deleteLegacyBox(_boxKey(boxName));
    }
    await _deleteBox(_legacyChatsStorageKey);
    await _deleteLegacyBox(_legacyChatsStorageKey);
  }

  Future<String?> recoverMediaFromLegacy({
    required String peerId,
    required String messageId,
    required String fileName,
    String? previousPath,
    bool allowPickedImageRecovery = false,
    int? expectedSizeBytes,
  }) async {
    return _mediaStore.recoverLegacyMedia(
      peerId: peerId,
      messageId: messageId,
      fileName: fileName,
      previousPath: previousPath,
      allowPickedImageRecovery: allowPickedImageRecovery,
      expectedSizeBytes: expectedSizeBytes,
    );
  }
}

/// Mutable non-secret application state in canonical encrypted SQLite.
class ApplicationStateBox {
  final StorageService _service;
  final String _boxName;

  ApplicationStateBox._(this._service, this._boxName);

  Iterable<dynamic> get values => _service._boxData(_boxName).values;

  Iterable<String> get keys => _service._boxData(_boxName).keys;

  dynamic get(String key) => _service._boxData(_boxName)[key];

  /// Current, capped SQLCipher subtree, without loading the surrounding box.
  Future<Object?> readBoundedPath(List<String> path) {
    _service._requireReady();
    return _service._applicationState.readPath(
      _service._boxKey(_boxName),
      path,
    );
  }

  /// Serialize a bounded workflow with foreground and other process writers.
  Future<T> withMutationLock<T>(Future<T> Function() operation) =>
      ApplicationPersistence.withMutationLock(
        _service._boxKey(_boxName),
        operation,
      );

  /// Reads only selected capped map subtrees and commits their replacements
  /// together. Does not load sibling profiles/contacts or publish partial cache.
  Future<void> updateBoundedPaths(
    List<List<String>> paths,
    List<Object?> Function(List<Object?> current) mutate,
  ) async {
    _service._requireReady();
    if (paths.isEmpty || paths.length > 8) {
      throw ArgumentError('Invalid selection');
    }
    await withMutationLock(() async {
      final current = <Object?>[];
      for (final path in paths) {
        current.add(await readBoundedPath(path));
      }
      final updated = mutate(current);
      if (updated.length != paths.length) throw StateError('Invalid mutation');
      await _service._applicationState.writePaths(_service._boxKey(_boxName), {
        for (var i = 0; i < paths.length; i++)
          if (!CanonicalApplicationState.sameState(current[i], updated[i]))
            paths[i]: updated[i],
      });
      // Foreground owners must observe updates to their admitted box too.
      if (!_service._boundedInbound) {
        final raw = await _service._readBox(_service._boxKey(_boxName));
        _service._boxes[_boxName] = Map<String, dynamic>.from(
          raw == null ? <String, dynamic>{} : jsonDecode(raw) as Map,
        );
      }
    });
  }

  /// Refresh one admitted record for existing synchronous policy APIs. Never
  /// writes persistence or loads siblings. Full lifetimes keep their own cache.
  Future<void> refreshBoundedEntry(String key) async {
    if (!_service._boundedInbound) {
      return;
    }
    final value = await readBoundedPath([key]);
    _service._boxes[_boxName]![key] = value;
  }

  /// Reads the committed value, including writes from a headless isolate.
  /// Does not replace the in-memory box while a local mutation is in flight.
  Future<dynamic> readLatest(String key) async {
    _service._requireReady();
    if (_service._boundedInbound) return readBoundedPath([key]);
    final raw = await _service._readBox(_service._boxKey(_boxName));
    if (raw == null) return null;
    return (jsonDecode(raw) as Map<String, dynamic>)[key];
  }

  Future<void> put(String key, dynamic value) async {
    _service._requireReady();
    if (_service._boundedInbound) {
      await _service._applicationState.writeEntry(
        _service._boxKey(_boxName),
        key,
        value,
      );
      _service._boxes[_boxName]![key] = value;
      return;
    }
    await _service._mutateBox(_boxName, (box) => box[key] = value);
  }

  Future<void> delete(String key) async {
    _service._requireReady();
    await _service._mutateBox(_boxName, (box) => box.remove(key));
  }

  /// Rebuilds one value from the latest committed state in a transaction. Use this for collection-valued state shared with a headless isolate.
  Future<void> update(String key, dynamic Function(dynamic current) mutate) {
    _service._requireReady();
    if (_service._boundedInbound) {
      return ApplicationPersistence.withMutationLock(
        _service._boxKey(_boxName),
        () async {
          final current = await readBoundedPath([key]);
          await put(key, mutate(current));
        },
      );
    }
    return _service._mutateBox(_boxName, (box) => box[key] = mutate(box[key]));
  }

  /// Atomically updates related keys from the latest committed box.
  Future<void> updateAll(void Function(Map<String, dynamic> box) mutate) {
    _service._requireReady();
    return _service._mutateBox(_boxName, mutate);
  }

  Future<void> clear() async {
    _service._requireReady();
    await _service._mutateBox(_boxName, (box) => box.clear());
  }
}

// Legacy type alias only; this is not platform secure-storage semantics.
@Deprecated("Use ApplicationStateBox for mutable application state")
typedef SecureStorageBox = ApplicationStateBox;

class _GroupSecretStateBox
    implements
        SecretStateBox,
        AtomicSecretStateBox,
        HistoricalSecretStateBox,
        GroupKeyDeliveryProvider {
  _GroupSecretStateBox(this._service);
  final StorageService _service;

  @override
  GroupKeyDeliveryStore? get deliveryStore {
    _service._requireReady();
    return _service._groupKeyHistory;
  }

  @override
  Iterable<String> get keys =>
      _service._boxData(StorageService.groupKeysBox).keys;
  @override
  dynamic get(String key) =>
      _service._boxData(StorageService.groupKeysBox)[key];
  @override
  Future<dynamic> readLatest(String key) async {
    _service._boxData(StorageService.groupKeysBox);
    final history = _service._groupKeyHistory;
    if (history != null) {
      final id = _groupId(key);
      return (await history.snapshot(groupIds: [id]))[key];
    }
    final raw = await _service.secretStore.read('peerlink.group_keys');
    if (_service._boundedInbound && raw != null && raw.length > 64 * 1024) {
      throw StateError('Group secret exceeds bounded admission');
    }
    return raw == null ? null : decodeSecretState(raw)[key];
  }

  @override
  Future<void> put(String key, dynamic value) => putAll({key: value});
  @override
  Future<void> putAll(Map<String, dynamic> values) => _write(values, null);
  @override
  Future<void> compareAndPutAll(
    Map<String, dynamic> expected,
    Map<String, dynamic> values,
  ) => _write(values, expected);

  Future<void> _write(
    Map<String, dynamic> values,
    Map<String, dynamic>? expected,
  ) async {
    _service._boxData(StorageService.groupKeysBox);
    final history = _service._groupKeyHistory;
    if (history != null) {
      await ApplicationPersistence.withMutationLock(
        'canonical_storage_v2',
        () async {
          await history.requireComplete();
          await history.write(values, expected);
        },
      );
      final ids = values.keys.map(_groupId).toSet().toList();
      _service._boxes[StorageService.groupKeysBox]!.addAll(
        await history.snapshot(groupIds: ids),
      );
      return;
    }
    await _mutate((box) {
      if (expected != null &&
          expected.entries.any((entry) => box[entry.key] != entry.value)) {
        throw StateError('Group state changed during bounded delivery');
      }
      box.addAll(values);
    });
  }

  String _groupId(String key) {
    for (final prefix in [
      CanonicalGroupKeyStore.keyPrefix,
      CanonicalGroupKeyStore.versionPrefix,
    ]) {
      if (key.startsWith(prefix)) return key.substring(prefix.length);
    }
    throw StateError('Unsupported canonical group key alias');
  }

  @override
  Future<({String keyBase64, int version})?> readCurrent(String groupId) async {
    _service._requireReady();
    final history = _service._groupKeyHistory;
    if (history != null) return history.readCurrent(groupId);
    final key = get('${CanonicalGroupKeyStore.keyPrefix}$groupId');
    final version = get('${CanonicalGroupKeyStore.versionPrefix}$groupId');
    return key is String && version is int
        ? (keyBase64: key, version: version)
        : null;
  }

  @override
  Future<String?> readVersion(String groupId, int version) async {
    _service._requireReady();
    return _service._groupKeyHistory?.readVersion(groupId, version);
  }

  @override
  Future<List<String>> readCandidates(String groupId, {int limit = 8}) async {
    _service._requireReady();
    final history = _service._groupKeyHistory;
    if (history != null) return history.readCandidates(groupId, limit: limit);
    final key = get('${CanonicalGroupKeyStore.keyPrefix}$groupId');
    return key is String ? [key] : [];
  }

  @override
  Future<void> delete(String key) async {
    _service._requireReady();
    final history = _service._groupKeyHistory;
    if (history != null) {
      final id = _groupId(key);
      await ApplicationPersistence.withMutationLock(
        'canonical_storage_v2',
        () async {
          await history.requireComplete();
          await history.forgetCurrent(id);
        },
      );
      _service._boxes[StorageService.groupKeysBox]!
        ..remove('${CanonicalGroupKeyStore.keyPrefix}$id')
        ..remove('${CanonicalGroupKeyStore.versionPrefix}$id');
      return;
    }
    await _mutate((box) => box.remove(key));
  }

  @override
  Future<void> clear() async {
    _service._requireReady();
    if (_service._groupKeyHistory case final history?) {
      await ApplicationPersistence.withMutationLock(
        'canonical_storage_v2',
        () async {
          await history.requireComplete();
          await history.forgetCurrent(null);
        },
      );
      _service._boxes[StorageService.groupKeysBox]!.clear();
      return;
    }
    await _mutate((box) => box.clear());
  }

  Future<void> _mutate(void Function(Map<String, dynamic>) mutate) {
    _service._boxData(StorageService.groupKeysBox);
    return _service._mutateBox(StorageService.groupKeysBox, mutate);
  }
}
