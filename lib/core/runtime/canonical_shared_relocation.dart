// SPDX-License-Identifier: MPL-2.0
part of 'canonical_storage_migration.dart';

/// Fixed, exportable failure classification without paths or database errors.
class CanonicalRelocationFailure extends StateError
    implements DiagnosticFailure {
  CanonicalRelocationFailure(this.diagnosticReason)
    : super('Canonical relocation unavailable');

  @override
  final DiagnosticReason diagnosticReason;
}

/// Foreground-only extension of the existing migration owner. Composition must
/// hold the native shared lifetime lease and close ALL repository/media handles
/// before calling; this is deliberately not wired to production startup yet.
extension CanonicalSharedRelocation on CanonicalStorageMigration {
  static const sharedReadyPath = 'migration/shared-ready-v1';

  /// Direct legacy/fresh preparation uses the same authenticated shared
  /// admission journal as relocation, without copying or re-encrypting data.
  Future<void> completeDirectSharedRoot() async {
    requireComplete();
    final db = _relocationOpen(
      '${root.path}/${CanonicalDatabase.relativePath}',
      key,
    );
    try {
      if (db
              .select("SELECT phase FROM group_key_promotion WHERE id=1")
              .singleOrNull?['phase'] !=
          'complete') {
        throw StateError('Group key promotion is incomplete');
      }
      db.execute(
        'CREATE TABLE IF NOT EXISTS canonical_shared_relocation '
        '(id INTEGER PRIMARY KEY CHECK(id=1), phase TEXT NOT NULL, manifest TEXT NOT NULL)',
      );
      if (db.select('SELECT 1 FROM canonical_shared_relocation').isNotEmpty &&
          _relocationPhase(db) != 'complete') {
        throw StateError('Shared promotion is incomplete');
      }
      db.execute(
        "INSERT OR IGNORE INTO canonical_shared_relocation VALUES(1,'complete','{}')",
      );
      _checkpointRelocationDatabase(db);
    } finally {
      db.close();
    }
    await _publishSharedReady(root);
  }

  /// Read the existing authenticated relocation journal without creating it.
  String? sharedRelocationPhase() {
    final db = _relocationOpen(
      '${root.path}/${CanonicalDatabase.relativePath}',
      key,
    );
    try {
      if (db
          .select(
            "SELECT 1 FROM sqlite_master WHERE name='canonical_shared_relocation'",
          )
          .isEmpty) {
        return null;
      }
      return _relocationPhase(db);
    } finally {
      db.close();
    }
  }

  Future<void> relocateToSharedRoot({
    required Directory destination,
    required Future<void> Function(Directory) prepareProtectedDestination,
    required Future<void> Function(Directory) verifyDestination,
    required Future<void> Function(String) checkpoint,
  }) => AppFileLogger.instance.withFileWritesSuspended(
    () => ApplicationPersistence.withMutationLock('canonical_storage_v2', () async {
      await _requireRelocationTree(root);
      await _requireRelocationTree(destination);
      bindDiagnosticJournal(
        relocation: true,
        journalRoot:
            await File(
              '${root.path}/${CanonicalDatabase.relativePath}',
            ).exists()
            ? root
            : destination,
      );
      return diagnosticContext.run(
        () => diagnosticContext.trace(
          DiagnosticEventCode.relocationStarted,
          DiagnosticComponent.storage,
          DiagnosticStage.operation,
          () async {
            Future<void> observed(String phase) async {
              final code = switch (phase) {
                'source_sealed' => DiagnosticCheckpoint.sourceSealed,
                'database_copied' => DiagnosticCheckpoint.databaseCopied,
                'media_transferred' => DiagnosticCheckpoint.mediaCopied,
                'destination_verified' =>
                  DiagnosticCheckpoint.destinationVerified,
                'promoted' => DiagnosticCheckpoint.rootPromoted,
                'before_source_cleanup' => DiagnosticCheckpoint.beforeCleanup,
                'source_file_removed' => DiagnosticCheckpoint.sourceFileRemoved,
                'source_removed' => DiagnosticCheckpoint.sourceRemoved,
                'complete' => DiagnosticCheckpoint.completeDurable,
                'shared_ready' => DiagnosticCheckpoint.sharedReady,
                _ => null,
              };
              if (code != null) {
                diagnosticContext.event(
                  DiagnosticEventCode.relocationCheckpoint,
                  DiagnosticComponent.storage,
                  DiagnosticStage.checkpoint,
                  DiagnosticResult.success,
                  checkpoint: code,
                );
              }
              await checkpoint(phase);
            }

            final source = Directory(await root.resolveSymbolicLinks());
            final target = Directory(await destination.resolveSymbolicLinks());
            if (source.path == target.path ||
                target.path.startsWith('${source.path}/') ||
                source.path.startsWith('${target.path}/') ||
                root.absolute.path != source.path ||
                destination.absolute.path != target.path) {
              throw StateError('Invalid shared relocation roots');
            }
            await prepareProtectedDestination(target);
            await _requireRelocationTree(target);
            final targetFile = File(
              '${target.path}/${CanonicalDatabase.relativePath}',
            );
            Database? destinationDb;
            Database? sourceDb;
            try {
              if (await targetFile.exists()) {
                destinationDb = _relocationOpen(targetFile.path, key);
                final phase = _relocationPhase(destinationDb);
                diagnosticContext.event(
                  DiagnosticEventCode.migrationRecovery,
                  DiagnosticComponent.storage,
                  DiagnosticStage.recovery,
                  DiagnosticResult.start,
                );
                if (phase == 'complete') {
                  if (await File(
                    '${source.path}/${CanonicalDatabase.relativePath}',
                  ).exists()) {
                    throw StateError('Obsolete authoritative root remains');
                  }
                  await verifyDestination(target);
                  await _publishSharedReady(target);
                  return;
                }
              }
              final promoted =
                  destinationDb != null &&
                  _relocationPhase(destinationDb) == 'promoted';
              final sourceFile = File(
                '${source.path}/${CanonicalDatabase.relativePath}',
              );
              if (!promoted || await sourceFile.exists()) {
                requireComplete();
                sourceDb = _relocationOpen(sourceFile.path, key);
                if (sourceDb
                        .select(
                          "SELECT phase FROM group_key_promotion WHERE id=1",
                        )
                        .singleOrNull?['phase'] !=
                    'complete') {
                  throw StateError('Group key promotion is incomplete');
                }
                await _requireRelocationTree(source);
                if (!promoted) {
                  final nativeReady = File(
                    '${source.path}/${CanonicalStorageMigration.nativeReadinessPath}',
                  );
                  if (await nativeReady.exists()) await nativeReady.delete();
                  sourceDb.execute(
                    'CREATE TABLE IF NOT EXISTS canonical_shared_relocation '
                    '(id INTEGER PRIMARY KEY CHECK(id=1), phase TEXT NOT NULL, manifest TEXT NOT NULL)',
                  );
                  final files = await _relocationFiles(source);
                  final encoded = jsonEncode(files);
                  final existing = sourceDb.select(
                    'SELECT manifest FROM canonical_shared_relocation WHERE id=1',
                  );
                  if (existing.isNotEmpty &&
                      existing.single['manifest'] != encoded) {
                    throw CanonicalRelocationFailure(
                      DiagnosticReason.integrityMismatch,
                    );
                  }
                  // A killed DB-copy worker may leave only its encrypted staging file.
                  // Its source checkpoint must predate this attempt; foreign files are
                  // never adopted merely because the destination lacks a main DB.
                  final candidateFiles = await target
                      .list(recursive: true, followLinks: false)
                      .where(
                        (entry) =>
                            entry is File &&
                            !_isRelocationDiagnostic(target, entry.path),
                      )
                      .toList();
                  if (destinationDb == null && candidateFiles.isNotEmpty) {
                    if (existing.isEmpty) {
                      throw CanonicalRelocationFailure(
                        DiagnosticReason.foreignStorageFile,
                      );
                    }
                    for (final entry in candidateFiles) {
                      if (entry is File &&
                          entry.path != '${targetFile.path}.relocation') {
                        throw CanonicalRelocationFailure(
                          DiagnosticReason.foreignStorageFile,
                        );
                      }
                    }
                  }
                  if (destinationDb != null) {
                    CanonicalDatabase.verifyRelocatedCopy(
                      sourceDb,
                      destinationDb,
                    );
                  }
                  sourceDb.execute(
                    "INSERT OR IGNORE INTO canonical_shared_relocation VALUES(1,'copying',?)",
                    [encoded],
                  );
                  _checkpointRelocationDatabase(sourceDb);
                  await observed('source_sealed');
                  destinationDb?.close();
                  destinationDb = null;
                  final stage = File('${targetFile.path}.relocation');
                  await stage.parent.create(recursive: true);
                  await _copyRelocationFile(
                    sourceFile,
                    stage,
                    onChunk: () => checkpoint('database_copy_chunk'),
                  );
                  // No WAL from an earlier interrupted candidate is allowed.
                  for (final suffix in ['-wal', '-shm', '-journal']) {
                    final file = File('${targetFile.path}$suffix');
                    if (await file.exists()) {
                      throw StateError(
                        'Shared candidate needs explicit WAL recovery',
                      );
                    }
                  }
                  await stage.rename(targetFile.path);
                  destinationDb = _relocationOpen(targetFile.path, key);
                  CanonicalDatabase.verifyRelocatedCopy(
                    sourceDb,
                    destinationDb,
                  );
                  await observed('database_copied');
                  for (final entry in files.entries) {
                    final output = File('${target.path}/${entry.key}');
                    if (await output.exists() &&
                        await _relocationDigest(output) == entry.value) {
                      continue;
                    }
                    await _copyRelocationFile(
                      File('${source.path}/${entry.key}'),
                      File('${output.path}.relocation'),
                      onChunk: () => checkpoint('media_copy_chunk'),
                    );
                    await File('${output.path}.relocation').rename(output.path);
                    await observed('media_transferred');
                  }
                  await _verifyRelocationFiles(target, files);
                  CanonicalDatabase.verifyRelocatedCopy(
                    sourceDb,
                    destinationDb,
                  );
                  await verifyDestination(target);
                  await observed('destination_verified');
                  _relocationSetPhase(destinationDb, 'promoted');
                  await observed('promoted');
                }
              }
              final db = destinationDb;
              if (_relocationPhase(db) != 'promoted') {
                throw StateError('Shared promotion is incomplete');
              }
              final manifest = Map<String, String>.from(
                jsonDecode(
                      db
                              .select(
                                'SELECT manifest FROM canonical_shared_relocation WHERE id=1',
                              )
                              .single['manifest']
                          as String,
                    )
                    as Map,
              );
              await _verifyRelocationFiles(target, manifest);
              await verifyDestination(target);
              if (sourceDb != null) {
                CanonicalDatabase.verifyRelocatedCopy(sourceDb, db);
              }
              await observed('before_source_cleanup');
              // Scoped cleanup, never recursive deletion of a user root. Interrupted
              // unlink resumes from the authenticated manifest in the promoted DB.
              for (final entry in manifest.entries) {
                final file = File('${source.path}/${entry.key}');
                if (await file.exists()) {
                  if (await _relocationDigest(file) != entry.value) {
                    throw StateError('Obsolete source changed');
                  }
                  await file.delete();
                  await observed('source_file_removed');
                }
              }
              sourceDb?.close();
              sourceDb = null;
              for (final suffix in ['-wal', '-shm', '-journal', '']) {
                final file = File('${sourceFile.path}$suffix');
                if (await file.exists()) await file.delete();
              }
              // Empty directories and the non-authoritative lock remain at source;
              // no canonical DB, media, settings or secret mirror remains there.
              await observed('source_removed');
              await _requireRelocationTree(source);
              if ((await _relocationFiles(source)).isNotEmpty) {
                throw StateError('Obsolete canonical files remain');
              }
              _relocationSetPhase(db, 'complete');
              await observed('complete');
              await _publishSharedReady(target);
              await observed('shared_ready');
              diagnosticContext.event(
                DiagnosticEventCode.relocationCompleted,
                DiagnosticComponent.storage,
                DiagnosticStage.completion,
                DiagnosticResult.success,
              );
            } finally {
              sourceDb?.close();
              destinationDb?.close();
            }
          },
        ),
      );
    }),
  );

  static Database _relocationOpen(String path, String key) {
    final db = sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      CanonicalDatabase.configure(db, key);
      db.execute('PRAGMA busy_timeout=0');
      db.execute('PRAGMA synchronous=FULL');
      if (db.select('PRAGMA integrity_check').single.values.first != 'ok' ||
          db.select('PRAGMA cipher_integrity_check').isNotEmpty ||
          db.select('PRAGMA foreign_key_check').isNotEmpty) {
        throw StateError('Shared database authentication failed');
      }
      return db;
    } catch (_) {
      db.close();
      throw CanonicalRelocationFailure(DiagnosticReason.authenticationFailure);
    }
  }

  static String? _relocationPhase(Database db) {
    if (db
        .select(
          "SELECT 1 FROM sqlite_master WHERE name='canonical_shared_relocation'",
        )
        .isEmpty) {
      throw CanonicalRelocationFailure(DiagnosticReason.foreignStorageFile);
    }
    final phase =
        db
                .select(
                  'SELECT phase FROM canonical_shared_relocation WHERE id=1',
                )
                .singleOrNull?['phase']
            as String?;
    if (!['copying', 'promoted', 'complete'].contains(phase)) {
      throw CanonicalRelocationFailure(DiagnosticReason.integrityFailure);
    }
    return phase;
  }

  static void _checkpointRelocationDatabase(Database db) {
    if (db.select('PRAGMA wal_checkpoint(TRUNCATE)').single.values.first != 0) {
      throw StateError('Canonical writer is active');
    }
  }

  static void _relocationSetPhase(Database db, String phase) {
    db.execute('UPDATE canonical_shared_relocation SET phase=? WHERE id=1', [
      phase,
    ]);
    _checkpointRelocationDatabase(db);
  }

  static Future<void> _requireRelocationTree(Directory directory) async {
    var count = 0;
    await for (final entry in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (++count > 100000 ||
          entry is Link ||
          await entry.resolveSymbolicLinks() != entry.absolute.path) {
        throw CanonicalRelocationFailure(DiagnosticReason.invalidCanonicalRoot);
      }
    }
  }

  static Future<Map<String, String>> _relocationFiles(Directory source) async {
    final files = <String, String>{};
    await for (final entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final name = entity.path.substring(source.path.length + 1);
      // The logger owns these protected diagnostic files. Its existing root
      // handoff closes private writers before relocation; preserve the files
      // in place rather than adopting them into the canonical data manifest.
      if (_isRelocationDiagnostic(source, entity.path) ||
          name == CanonicalDatabase.relativePath ||
          RegExp(r'^database/peerlink.sqlite-(wal|shm)$').hasMatch(name) ||
          RegExp(
            r'^secure_storage/box_mutations.sqlite(-journal)?$',
          ).hasMatch(name)) {
        continue;
      }
      if (name != CanonicalDatabase.readinessMarker &&
          !RegExp(
            r'^media/objects/[0-9a-f]{2}/[0-9a-f]{32}\.plm$',
          ).hasMatch(name)) {
        throw CanonicalRelocationFailure(DiagnosticReason.foreignStorageFile);
      }
      files[name] = await _relocationDigest(entity);
    }
    return Map.fromEntries(
      files.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    );
  }

  static Future<String> _relocationDigest(File file) async =>
      (await sha256.bind(file.openRead()).single).toString();

  static Future<void> _copyRelocationFile(
    File source,
    File target, {
    Future<void> Function()? onChunk,
  }) async {
    await target.parent.create(recursive: true);
    final input = await source.open();
    RandomAccessFile? output;
    try {
      output = await target.open(mode: FileMode.write);
      while (true) {
        final bytes = await input.read(256 * 1024);
        if (bytes.isEmpty) break;
        await output.writeFrom(bytes);
        await onChunk?.call();
      }
      await output.flush();
    } finally {
      try {
        await output?.close();
      } finally {
        await input.close();
      }
    }
    if (await _relocationDigest(source) != await _relocationDigest(target)) {
      throw StateError('Shared ciphertext transfer verification failed');
    }
  }

  static Future<void> _verifyRelocationFiles(
    Directory target,
    Map<String, String> files,
  ) async {
    await _requireRelocationTree(target);
    final allowed = {
      ...files.keys,
      CanonicalDatabase.relativePath,
      for (final suffix in ['-wal', '-shm', '-journal'])
        '${CanonicalDatabase.relativePath}$suffix',
      CanonicalStorageMigration.nativeReadinessPath,
      '${CanonicalStorageMigration.nativeReadinessPath}.tmp',
      sharedReadyPath,
      '$sharedReadyPath.tmp',
    };
    await for (final entry in target.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entry is File &&
          !_isRelocationDiagnostic(target, entry.path) &&
          !allowed.contains(entry.path.substring(target.path.length + 1))) {
        throw CanonicalRelocationFailure(DiagnosticReason.foreignStorageFile);
      }
    }
    for (final entry in files.entries) {
      if (await _relocationDigest(File('${target.path}/${entry.key}')) !=
          entry.value) {
        throw StateError('Shared destination changed');
      }
    }
  }

  static bool _isRelocationDiagnostic(Directory root, String path) => RegExp(
    r'^logs/app-v2(?:_\d+)?\.log$',
  ).hasMatch(path.substring(root.path.length + 1));

  static Future<void> _publishSharedReady(Directory target) async {
    // The shared certificate cannot bypass the existing native/private gate.
    final canonical = File(
      '${target.path}/${CanonicalDatabase.readinessMarker}',
    );
    if (!await canonical.exists() ||
        await canonical.readAsString() != 'complete') {
      throw StateError('Canonical database readiness unavailable');
    }
    final privateReady = File(
      '${target.path}/${CanonicalStorageMigration.nativeReadinessPath}',
    );
    final privateStage = File('${privateReady.path}.tmp');
    await privateStage.writeAsString('complete', flush: true);
    await privateStage.rename(privateReady.path);
    final ready = File('${target.path}/$sharedReadyPath');
    await ready.parent.create(recursive: true);
    final stage = File('${ready.path}.tmp');
    await stage.writeAsString('complete', flush: true);
    await stage.rename(ready.path);
  }

  /// Existing-only admission. Called after the platform lease and certificate,
  /// before opening repositories or allowing network/ACK work.
  void requireSharedComplete() {
    requireComplete();
    final db = _relocationOpen(
      '${root.path}/${CanonicalDatabase.relativePath}',
      key,
    );
    try {
      if (_relocationPhase(db) != 'complete' ||
          db
                  .select("SELECT phase FROM group_key_promotion WHERE id=1")
                  .singleOrNull?['phase'] !=
              'complete') {
        throw StateError('Shared canonical admission unavailable');
      }
    } finally {
      db.close();
    }
  }

  /// Operator-only immutable read-back under a quiescent native EX lease.
  /// Never repairs markers, checkpoints WAL, promotes keys or grants readiness.
  /// A live/recovery sidecar is evidence to defer, never something to remove.
  void attestSharedComplete({
    void Function(DiagnosticCheckpoint)? onCheckpoint,
  }) {
    T step<T>(DiagnosticCheckpoint checkpoint, T Function() action) {
      onCheckpoint?.call(checkpoint);
      void event(
        DiagnosticResult result, [
        DiagnosticReason reason = DiagnosticReason.none,
      ]) => diagnosticContext.event(
        DiagnosticEventCode.storageIntegrity,
        DiagnosticComponent.storage,
        DiagnosticStage.validation,
        result,
        checkpoint: checkpoint,
        reason: reason,
      );
      event(DiagnosticResult.start);
      try {
        final result = action();
        event(DiagnosticResult.success);
        return result;
      } catch (error) {
        final classified = classifyDiagnosticError(error);
        final reason = classified == DiagnosticReason.unclassifiedError
            ? DiagnosticReason.authenticationFailure
            : classified;
        event(
          reason == DiagnosticReason.migrationDeferred
              ? DiagnosticResult.deferred
              : DiagnosticResult.failed,
          reason,
        );
        throw DiagnosticException(
          DiagnosticFailureDetails(
            context: diagnosticContext,
            eventCode: DiagnosticEventCode.storageIntegrity,
            stage: DiagnosticStage.validation,
            reason: reason,
          ),
        );
      }
    }

    final file = File('${root.path}/${CanonicalDatabase.relativePath}');
    step(DiagnosticCheckpoint.attestationSidecars, () {
      try {
        CanonicalDatabase.requireNoAttestationSidecars(file);
      } catch (_) {
        throw CanonicalRelocationFailure(DiagnosticReason.migrationDeferred);
      }
    });
    Database? db;
    try {
      final opened = step(
        DiagnosticCheckpoint.attestationIntegrity,
        () => CanonicalDatabase.openForAttestation(
          root: root,
          key: key,
          maxBytes: CanonicalStorageMigration.evidenceLimit,
        ),
      );
      db = opened;
      _validateSharedJournals(opened, step);
    } finally {
      db?.close();
    }
  }
}
