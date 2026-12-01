// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import '../security/secret_store.dart';
import '../security/legacy_secret_migration.dart';
import '../security/secret_state_box.dart';
import '../security/historical_group_key_recovery.dart';
import 'canonical_database.dart';
import 'application_persistence.dart';
import 'storage_service_paths.dart';
import 'storage_migration_progress.dart';
import 'app_file_logger.dart';
import 'structured_diagnostic.dart';

part 'canonical_shared_relocation.dart';
part 'canonical_shared_admission.dart';
part 'canonical_archive_cleanup.dart';

/// Versioned readiness/cleanup gate, owned by the existing StorageService.
/// No feature state is imported here. Recovery evidence is never an authority.
class CanonicalStorageMigration {
  CanonicalStorageMigration({
    required this.root,
    required this.key,
    required this.secrets,
    required this.historicalRoots,
    this.primaryLegacyRoot,
    this.onPhase,
    this.onProgress,
    DiagnosticContext? diagnosticContext,
  }) : diagnosticContext = diagnosticContext ?? AppFileLogger.context;
  DiagnosticContext diagnosticContext;

  void bindDiagnosticJournal({
    Directory? journalRoot,
    bool relocation = false,
  }) {
    final db = sqlite3.open(
      '${(journalRoot ?? root).path}/${CanonicalDatabase.relativePath}',
      mode: OpenMode.readWrite,
    );
    try {
      CanonicalDatabase.configure(db, key);
      diagnosticContext = diagnosticContext.withStorageJournal(
        db,
        relocation: relocation,
      );
    } finally {
      db.close();
    }
  }

  Future<void> _observeMigration(
    DiagnosticCheckpoint checkpoint,
    Future<void> Function() operation,
  ) async {
    diagnosticContext.event(
      DiagnosticEventCode.migrationCheckpoint,
      DiagnosticComponent.storage,
      DiagnosticStage.checkpoint,
      DiagnosticResult.start,
      checkpoint: checkpoint,
    );
    try {
      await operation();
    } catch (error) {
      diagnosticContext.event(
        DiagnosticEventCode.migrationCheckpoint,
        DiagnosticComponent.storage,
        DiagnosticStage.checkpoint,
        DiagnosticResult.failed,
        checkpoint: checkpoint,
        reason: classifyDiagnosticError(error),
      );
      rethrow;
    }
  }

  final void Function(String)? onPhase;
  final void Function(StorageMigrationProgress)? onProgress;
  final Directory root;
  final String key;
  final SecretStore secrets;
  final List<Directory> historicalRoots;
  final Directory? primaryLegacyRoot;
  String? get _sourceContainer => [root, ...historicalRoots]
      .map(
        (source) => StorageServicePaths.iosContainerForMediaRoot(
          '${source.path}/media',
        ),
      )
      .whereType<String>()
      .firstOrNull;
  static const version = 2;
  static const nativeReadinessPath = 'migration/exclusive-ready-v2';
  static const evidenceLimit = 64 * 1024 * 1024;

  /// Observation checkpoint in the existing encrypted journal. It grants no
  /// readiness and contains no source paths or user content. Complete profiles
  /// never call this method or create this optional table.
  StorageMigrationProgress checkpointProgress(StorageMigrationProgress input) {
    final db = _open();
    try {
      db.execute(
        'CREATE TABLE IF NOT EXISTS canonical_storage_progress ('
        'id INTEGER PRIMARY KEY CHECK(id=1), stage INTEGER NOT NULL, '
        'fraction REAL NOT NULL, files INTEGER, total_files INTEGER, '
        'bytes INTEGER, total_bytes INTEGER, known INTEGER NOT NULL)',
      );
      final previous = db
          .select('SELECT * FROM canonical_storage_progress')
          .firstOrNull;
      final oldStage = previous?['stage'] as int? ?? 0;
      final stage = StorageMigrationStage
          .values[input.stage.index < oldStage ? oldStage : input.stage.index];
      double? measured;
      switch (input.stage) {
        case StorageMigrationStage.analysis:
          measured = null;
        case StorageMigrationStage.transfer:
          measured = input.byteFraction == null
              ? null
              : .15 + .45 * input.byteFraction!;
        case StorageMigrationStage.validation:
          measured = input.byteFraction == null
              ? null
              : .75 + .15 * input.byteFraction!;
        case StorageMigrationStage.cleanup:
          final counts = db
              .select(
                'SELECT count(*) AS total, coalesce(sum(cleaned),0) AS done '
                'FROM canonical_storage_sources',
              )
              .single;
          final total = counts['total'] as int;
          measured =
              .90 + .09 * (total == 0 ? 1 : (counts['done'] as int) / total);
        case StorageMigrationStage.complete:
          requireComplete();
          measured = 1;
      }
      final floor = switch (stage) {
        StorageMigrationStage.analysis => 0.0,
        // The early transfer observation precedes structured-data import.
        // Only the measured media callback proves that work has finished.
        StorageMigrationStage.transfer => 0.0,
        StorageMigrationStage.validation => .75,
        StorageMigrationStage.cleanup => .90,
        StorageMigrationStage.complete => 1.0,
      };
      final oldFraction = (previous?['fraction'] as num?)?.toDouble() ?? 0;
      var confirmed = measured ?? floor;
      if (confirmed < floor) confirmed = floor;
      if (confirmed < oldFraction) confirmed = oldFraction;
      if (stage != StorageMigrationStage.complete && confirmed > .99) {
        confirmed = .99;
      }
      final files = input.mediaFiles ?? previous?['files'] as int?;
      final totalFiles =
          input.mediaTotalFiles ?? previous?['total_files'] as int?;
      final bytes = input.mediaBytes ?? previous?['bytes'] as int?;
      final totalBytes =
          input.mediaTotalBytes ?? previous?['total_bytes'] as int?;
      final known =
          measured != null ||
          input.stage.index < oldStage && previous?['known'] == 1;
      db.execute(
        'INSERT OR REPLACE INTO canonical_storage_progress VALUES (1, ?, ?, ?, ?, ?, ?, ?)',
        [
          stage.index,
          confirmed,
          files,
          totalFiles,
          bytes,
          totalBytes,
          known ? 1 : 0,
        ],
      );
      return StorageMigrationProgress(
        stage,
        completed: input.completed,
        total: input.total,
        overallFraction: known ? confirmed : null,
        mediaFiles: files,
        mediaTotalFiles: totalFiles,
        mediaBytes: bytes,
        mediaTotalBytes: totalBytes,
      );
    } finally {
      db.close();
    }
  }

  StorageMigrationProgress? restoreProgress() {
    final db = _open();
    try {
      if (db
          .select(
            "SELECT 1 FROM sqlite_master WHERE name='canonical_storage_progress'",
          )
          .isEmpty) {
        return null;
      }
      final row = db
          .select('SELECT * FROM canonical_storage_progress WHERE id=1')
          .firstOrNull;
      if (row == null) return null;
      return StorageMigrationProgress(
        StorageMigrationStage.values[row['stage'] as int],
        overallFraction: row['known'] == 1
            ? (row['fraction'] as num).toDouble()
            : null,
        mediaFiles: row['files'] as int?,
        mediaTotalFiles: row['total_files'] as int?,
        mediaBytes: row['bytes'] as int?,
        mediaTotalBytes: row['total_bytes'] as int?,
      );
    } finally {
      db.close();
    }
  }

  static const mutableKeys = {
    'peerlink.contacts',
    'peerlink.settings',
    'peerlink.calls',
    'peerlink.group_meta',
    'peerlink.chats',
    'peerlink.storage_maintenance.version',
  };

  Database _open() {
    final db = sqlite3.open(
      '${root.path}/${CanonicalDatabase.relativePath}',
      mode: OpenMode.readWrite,
    );
    try {
      CanonicalDatabase.configure(db, key);
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  String get phase {
    final db = _open();
    try {
      if (db
          .select(
            "SELECT 1 FROM sqlite_master WHERE name='canonical_storage_migration'",
          )
          .isEmpty) {
        if (db
            .select(
              "SELECT 1 FROM sqlite_master WHERE name IN "
              "('canonical_storage_sources', 'canonical_storage_secret_imports', "
              "'media_versions') LIMIT 1",
            )
            .isNotEmpty) {
          throw StateError('Required canonical migration journal is missing');
        }
        return 'not_started';
      }
      final value =
          db.select(
                'SELECT phase FROM canonical_storage_migration WHERE version=?',
                [version],
              ).firstOrNull?['phase']
              as String? ??
          'missing';
      if (!const {
        'inventory',
        'staging',
        'canonical_promoted',
        'legacy_cleanup',
        'complete',
      }.contains(value)) {
        throw StateError('Invalid canonical migration phase');
      }
      return value;
    } finally {
      db.close();
    }
  }

  /// Bounded discovery of legacy presence, without hashing/importing media.
  /// Used only before the first journal exists; complete never enumerates roots.
  static Future<bool> hasLegacySources({
    required Directory root,
    required List<Directory> historicalRoots,
    required SecretStore secrets,
  }) async {
    for (final directory in [
      root,
      ...historicalRoots,
      for (final source in [root, ...historicalRoots])
        ?_legacyPickerRoot(source),
    ]) {
      if (!await directory.exists()) continue;
      await for (final entry in directory.list(followLinks: false)) {
        final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (directory.path == root.path &&
            ['database', 'migration', 'logs'].contains(name)) {
          continue;
        }
        if (directory.path == root.path &&
            ['secure_storage', 'media'].contains(name) &&
            entry is Directory) {
          await for (final child in entry.list(followLinks: false)) {
            final childName = child.uri.pathSegments
                .where((s) => s.isNotEmpty)
                .last;
            if (name == 'secure_storage' &&
                childName.startsWith('box_mutations.sqlite')) {
              continue;
            }
            return true;
          }
          continue;
        }
        return true;
      }
    }
    for (final key in mutableKeys) {
      if (await secrets.read(key) != null) return true;
    }
    return false;
  }

  static Directory? _legacyPickerRoot(Directory root) {
    final container = StorageServicePaths.iosContainerForMediaRoot(
      '${root.path}/media',
    );
    return container == null
        ? null
        : Directory('$container/Documents/picked_images');
  }

  void requireComplete() {
    if (phase != 'complete') {
      throw StateError('Canonical storage requires foreground migration');
    }
    final db = _open();
    try {
      if (db
          .select(
            "SELECT source, kind FROM canonical_storage_sources WHERE cleaned=0",
          )
          .any(
            (row) =>
                row['kind'] != 'obsolete_evidence' ||
                !_isDiagnosticLog(row['source'] as String),
          )) {
        throw StateError('Canonical storage requires foreground cleanup');
      }
    } finally {
      db.close();
    }
  }

  /// Derived admission certificate for callbacks that cannot open SQLCipher.
  /// The authenticated journal remains authoritative; only foreground publishes
  /// this after requireComplete under the existing mutation lease.
  Future<void> publishNativeReadiness() async {
    requireComplete();
    final target = File('${root.path}/$nativeReadinessPath');
    if (await target.exists() && await target.readAsString() == 'complete') {
      return;
    }
    final stage = File('${target.path}.tmp');
    await stage.parent.create(recursive: true);
    await stage.writeAsString('complete', flush: true);
    await stage.rename(target.path);
  }

  /// Diagnostics are disposable files owned by AppFileLogger, never migration
  /// evidence. Retained snapshots from older builds remain untouched.
  bool _isDiagnosticLog(String path) {
    final container = _sourceContainer;
    return [root, ...historicalRoots].any((directory) {
      final prefix = '${directory.path}/logs/';
      if (path.startsWith(prefix)) return true;
      if (container == null || !directory.path.startsWith('$container/')) {
        return false;
      }
      // Old journal rows can retain a previous iOS sandbox UUID.
      return path.contains(
        '${directory.path.substring(container.length)}/logs/',
      );
    });
  }

  Stream<FileSystemEntity> _migrationEntries(Directory directory) async* {
    await for (final entry in directory.list(followLinks: false)) {
      // Prune diagnostics completely: large log trees cannot consume migration
      // enumeration budgets or delay domain inventory.
      if (_isDiagnosticLog('${entry.path}/')) continue;
      yield entry;
      if (entry is Directory) yield* _migrationEntries(entry);
    }
  }

  void _retireDiagnosticGates(Database db) {
    for (final row in db.select(
      "SELECT source FROM canonical_storage_sources WHERE kind='obsolete_evidence' AND cleaned=0",
    )) {
      final path = row['source'] as String;
      if (_isDiagnosticLog(path)) {
        db.execute(
          'UPDATE canonical_storage_sources SET cleaned=1 WHERE source=?',
          [path],
        );
      }
    }
  }

  void _checkpoint(DiagnosticCheckpoint checkpoint) => diagnosticContext.event(
    DiagnosticEventCode.migrationCheckpoint,
    DiagnosticComponent.storage,
    DiagnosticStage.checkpoint,
    DiagnosticResult.success,
    checkpoint: checkpoint,
  );

  void _phase(Database db, String value) {
    db.execute(
      'INSERT OR REPLACE INTO canonical_storage_migration VALUES (?, ?)',
      [version, value],
    );
    // Inside BEGIN, publication is observed only AFTER the caller's COMMIT.
    if (!db.autocommit) return;
    final checkpoint = switch (value) {
      'canonical_promoted' => DiagnosticCheckpoint.promotedDurable,
      'legacy_cleanup' => DiagnosticCheckpoint.cleanupDurable,
      'complete' => DiagnosticCheckpoint.completeDurable,
      _ => null,
    };
    if (checkpoint != null) _checkpoint(checkpoint);
  }

  /// Migration-only source paths are rebased when iOS changes its sandbox UUID.
  /// Runtime object locators already use opaque relocatable media IDs.
  void rebaseSources() {
    final container = _sourceContainer;
    if (container == null) return;
    final db = _open();
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        for (final table in [
          'canonical_storage_sources',
          'canonical_storage_secret_imports',
          'media_legacy_sources',
          'media_picker_inventory',
        ]) {
          if (db.select(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
            [table],
          ).isEmpty) {
            continue;
          }
          for (final row in db.select('SELECT source FROM $table')) {
            final source = row['source'] as String;
            if (table == 'canonical_storage_sources' &&
                _isDiagnosticLog(source)) {
              continue;
            }
            String? rebased;
            for (final managed in [
              root,
              ...historicalRoots,
              Directory('$container/Documents/picked_images'),
            ]) {
              if (!managed.path.startsWith('$container/')) continue;
              final relative = managed.path.substring(container.length);
              final marker = '$relative/';
              final index = source.lastIndexOf(marker);
              if (index >= 0) {
                rebased = '$container${source.substring(index)}';
                break;
              }
            }
            if (rebased != null && rebased != source) {
              _rebaseSourceRow(db, table, source, rebased);
            }
          }
        }
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      db.close();
    }
  }

  /// iOS sandbox UUID changes can make two historical aliases resolve to the
  /// same current source. Rebase is therefore an idempotent merge, never a
  /// blind primary-key UPDATE.
  void _rebaseSourceRow(
    Database db,
    String table,
    String source,
    String rebased,
  ) {
    final current = db.select('SELECT * FROM $table WHERE source=?', [source]);
    if (current.isEmpty) return;
    final existing = db.select('SELECT * FROM $table WHERE source=?', [
      rebased,
    ]);
    if (existing.isEmpty) {
      db.execute('UPDATE $table SET source=? WHERE source=?', [
        rebased,
        source,
      ]);
      return;
    }

    final old = current.single;
    final next = existing.single;
    switch (table) {
      case 'canonical_storage_sources':
        if (old['kind'] != next['kind'] ||
            old['digest'] != next['digest'] ||
            !_sameBlob(old['evidence'], next['evidence'])) {
          throw StateError('Conflicting rebased canonical storage source');
        }
        db.execute(
          'UPDATE canonical_storage_sources SET cleaned=max(cleaned, ?) WHERE source=?',
          [old['cleaned'], rebased],
        );
        break;
      case 'canonical_storage_secret_imports':
        if (old['key'] != next['key'] || old['digest'] != next['digest']) {
          throw StateError('Conflicting rebased secret source');
        }
        break;
      case 'media_legacy_sources':
        if (old['object_id'] != next['object_id']) {
          throw StateError('Conflicting rebased media source');
        }
        db.execute(
          'UPDATE media_legacy_sources SET cleaned=max(cleaned, ?) WHERE source=?',
          [old['cleaned'], rebased],
        );
        break;
      case 'media_picker_inventory':
        if (old['size'] != next['size']) {
          throw StateError('Conflicting rebased picker source');
        }
        final oldState = old['state'] as String;
        final nextState = next['state'] as String;
        // Different aliases may have progressed to different restartable
        // states. Re-inventory is the conservative merged state; blocked/unknown
        // remain blocking and are never silently promoted.
        final merged = oldState == nextState
            ? oldState
            : (oldState == 'blocked' || nextState == 'blocked')
            ? 'blocked'
            : (oldState == 'unknown' || nextState == 'unknown')
            ? 'unknown'
            : 'inventoried';
        db.execute('UPDATE media_picker_inventory SET state=? WHERE source=?', [
          merged,
          rebased,
        ]);
        break;
      default:
        throw StateError('Unsupported migration source table');
    }
    db.execute('DELETE FROM $table WHERE source=?', [source]);
  }

  bool _sameBlob(Object? left, Object? right) {
    if (left == null || right == null) return left == right;
    if (left is! List<int> || right is! List<int>) return left == right;
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }

  /// Inventoried source digests and bounded recovery copies commit together.
  /// SQLite sources have already been exactly exported to encrypted snapshots.
  Future<void> inventory() async {
    bindDiagnosticJournal();
    await diagnosticContext.run(
      () => _observeMigration(DiagnosticCheckpoint.stagingDurable, _inventory),
    );
  }

  Future<void> _inventory() async {
    diagnosticContext.event(
      DiagnosticEventCode.migrationStarted,
      DiagnosticComponent.storage,
      DiagnosticStage.operation,
      DiagnosticResult.start,
    );
    if (phase != 'not_started') {
      diagnosticContext.event(
        DiagnosticEventCode.migrationRecovery,
        DiagnosticComponent.storage,
        DiagnosticStage.recovery,
        DiagnosticResult.start,
      );
    }
    final db = _open();
    try {
      final initial = phase == 'not_started';
      // Commit the initial inventory checkpoint with its tables. A crash in
      // source enumeration can then resume without accepting a missing row.
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute(
          'CREATE TABLE IF NOT EXISTS canonical_storage_migration (version INTEGER PRIMARY KEY, phase TEXT NOT NULL)',
        );
        db.execute(
          'CREATE TABLE IF NOT EXISTS canonical_storage_secret_imports (source TEXT PRIMARY KEY, key TEXT NOT NULL, digest TEXT NOT NULL)',
        );
        db.execute(
          'CREATE TABLE IF NOT EXISTS canonical_storage_sources (source TEXT PRIMARY KEY, kind TEXT NOT NULL, digest TEXT NOT NULL, evidence BLOB, cleaned INTEGER NOT NULL DEFAULT 0)',
        );
        if (initial) _phase(db, 'inventory');
        db.execute('COMMIT');
        if (initial) _checkpoint(DiagnosticCheckpoint.inventoryDurable);
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      _retireDiagnosticGates(db);
      if ([
        'canonical_promoted',
        'legacy_cleanup',
        'complete',
      ].contains(phase)) {
        return;
      }
      db.execute(
        'CREATE TABLE IF NOT EXISTS canonical_storage_platform_sources (key TEXT PRIMARY KEY, digest TEXT NOT NULL, cleaned INTEGER NOT NULL DEFAULT 0)',
      );
      db.execute('BEGIN IMMEDIATE');
      try {
        _phase(db, 'inventory');
        onPhase?.call('inventory');
        var count = 0;
        var evidenceBytes = db
            .select(
              'SELECT source, kind, evidence FROM canonical_storage_sources',
            )
            .fold<int>(0, (total, row) {
              if (row['kind'] == 'obsolete_evidence' &&
                  _isDiagnosticLog(row['source'] as String)) {
                return total;
              }
              final evidence = row['evidence'];
              return total + (evidence is List<int> ? evidence.length : 0);
            });
        for (final sourceRoot in [root, ...historicalRoots]) {
          if (!await sourceRoot.exists()) continue;
          if (await FileSystemEntity.type(
                sourceRoot.path,
                followLinks: false,
              ) !=
              FileSystemEntityType.directory) {
            throw StateError('Ambiguous storage root link');
          }
          await for (final entry in _migrationEntries(sourceRoot)) {
            final relative = entry.path.substring(sourceRoot.path.length + 1);
            if (relative == 'logs' || relative.startsWith('logs/')) continue;
            if (++count > 100000) {
              throw StateError('Storage inventory limit exceeded');
            }
            if (entry is Link) {
              throw StateError('Ambiguous storage source link');
            }
            if (entry is! File) continue;
            // Active encrypted targets and the live lease are not legacy input.
            if (sourceRoot.path == root.path &&
                (relative.startsWith('database/') ||
                    relative.startsWith('media/objects/') ||
                    relative.startsWith('migration/') ||
                    relative.startsWith(
                      'secure_storage/box_mutations.sqlite',
                    ))) {
              continue;
            }
            if (relative.startsWith('sqlite/peerlink_chat.sqlite-')) {
              continue; // WAL/SHM are validated with their database snapshot.
            }
            if (relative.startsWith('media/') && !relative.endsWith('.part')) {
              continue;
            }
            String kind;
            List<int>? evidence;
            final name = entry.uri.pathSegments.last;
            final secretKey = name.endsWith('.json')
                ? name.substring(0, name.length - 5)
                : '';
            if (relative.startsWith('secure_storage/') &&
                LegacySecretMigration.isSecretKey(secretKey)) {
              kind = 'secret';
            } else if (relative.startsWith('secure_storage/') &&
                name.endsWith('.json')) {
              // 3.14.3 and earlier file-backed fallback could contain
              // additional non-secret app state keys beyond the current typed
              // mutable-box allowlist. Security keys are handled above.
              kind =
                  (sourceRoot.path == root.path ||
                          sourceRoot.path == primaryLegacyRoot?.path) &&
                      mutableKeys.contains(secretKey)
                  ? 'active_state'
                  : 'state_evidence';
            } else if (RegExp(
              r'^secure_storage/peerlink\.settings\.json\.\d+(?:_\d+){3}\.tmp$',
            ).hasMatch(relative)) {
              // Historical interrupted atomic settings writes are bounded evidence.
              kind = 'obsolete_evidence';
            } else if (RegExp(
                  r'^secure_storage/peerlink\.[a-zA-Z0-9._-]+\.lock$',
                ).hasMatch(relative) &&
                await entry.length() == 0) {
              // An old file-backed group-key store can leave an empty lock.
              // Preserve it as evidence until the overall migration commits.
              kind = 'obsolete_evidence';
            } else if (RegExp(
              r'^sqlite/peerlink_chat\.sqlite(?:-wal|-shm|-journal)?$',
            ).hasMatch(relative)) {
              kind = 'database';
            } else if (relative.startsWith(
                  'secure_storage/box_mutations.sqlite',
                ) ||
                name.startsWith('.ios-') ||
                relative.endsWith('.part') ||
                relative.startsWith('migration/')) {
              // Preserve bounded obsolete diagnostics/staging as encrypted evidence.
              kind = 'obsolete_evidence';
            } else if (sourceRoot.path == root.path) {
              // A real update can contain app-owned files introduced by older
              // builds that are not part of today's typed source taxonomy.
              // Preserve bounded bytes as encrypted evidence, then remove the
              // plaintext only after canonical promotion. Unknown files in
              // separate historical/backup roots still block migration.
              kind = 'obsolete_evidence';
            } else {
              throw StateError(
                await _unknownLegacySourceDiagnostic(
                  sourceRoot: sourceRoot,
                  entry: entry,
                  relative: relative,
                  secretKey: secretKey,
                ),
              );
            }
            final digest = (await sha256.bind(entry.openRead()).first)
                .toString();
            final previous = db.select(
              'SELECT digest FROM canonical_storage_sources WHERE source=?',
              [entry.path],
            ).firstOrNull;
            if (previous != null) {
              if (previous['digest'] != digest) {
                throw StateError(
                  _sourceChangeDiagnostic(
                    'Inventoried storage source changed',
                    entry,
                    kind,
                    'digest_mismatch',
                  ),
                );
              }
              continue;
            }
            if (kind.endsWith('_evidence')) {
              final size = await entry.length();
              if (size > 16 * 1024 * 1024 ||
                  evidenceBytes + size > evidenceLimit) {
                throw StateError('Storage recovery evidence limit exceeded');
              }
              evidence = await entry.readAsBytes();
              if (kind == 'state_evidence' &&
                  secretKey == 'peerlink.settings') {
                Object? state;
                try {
                  state = jsonDecode(utf8.decode(evidence));
                } on FormatException {
                  throw StateError('Invalid historical state evidence');
                }
                if (state is! Map ||
                    state.keys.any(
                      (k) => k.toString().startsWith('peerlink.group_key'),
                    )) {
                  throw StateError(
                    'Historical settings secrets require explicit recovery',
                  );
                }
              }
              if (sha256.convert(evidence).toString() != digest) {
                throw StateError('Storage source changed during inventory');
              }
              evidenceBytes += size;
            }
            db.execute(
              'INSERT INTO canonical_storage_sources VALUES (?, ?, ?, ?, 0)',
              [entry.path, kind, digest, evidence],
            );
          }
        }
        _phase(db, 'staging');
        db.execute('COMMIT');
        _checkpoint(DiagnosticCheckpoint.stagingDurable);
        onPhase?.call('staging');
      } catch (_) {
        if (!db.autocommit) db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      db.close();
    }
  }

  Future<String> _unknownLegacySourceDiagnostic({
    required Directory sourceRoot,
    required File entry,
    required String relative,
    required String secretKey,
  }) async {
    final safeRelative = _safeRelative(relative);
    final name = entry.uri.pathSegments
        .where((part) => part.isNotEmpty)
        .lastOrNull;
    final extension = name == null || !name.contains('.')
        ? ''
        : name.substring(name.lastIndexOf('.'));
    int size = -1;
    try {
      size = await entry.length();
    } catch (_) {
      // Diagnostic only. The migration itself still fails closed.
    }
    final isSecureStorage = safeRelative.startsWith('secure_storage/');
    final isSecureJson = isSecureStorage && (name?.endsWith('.json') ?? false);
    final isSecret =
        isSecureJson && LegacySecretMigration.isSecretKey(secretKey);
    final isDatabase = RegExp(
      r'^sqlite/peerlink_chat\.sqlite(?:-wal|-shm|-journal)?$',
    ).hasMatch(safeRelative);
    final isMedia = safeRelative.startsWith('media/');
    final isLog = safeRelative.startsWith('logs/');
    final isIosMarker = name?.startsWith('.ios-') ?? false;
    final isPart = safeRelative.endsWith('.part');
    final isMigration = safeRelative.startsWith('migration/');
    final rootCategory = sourceRoot.path == root.path
        ? 'active_root'
        : 'historical_root';

    return 'Unknown legacy source blocks canonical cleanup: '
        'root=$rootCategory '
        'relative=$safeRelative '
        'name=${name ?? '<unknown>'} '
        'ext=${extension.isEmpty ? '<none>' : extension} '
        'size=$size '
        'checks='
        'secure_storage:$isSecureStorage,'
        'secure_json:$isSecureJson,'
        'secret:$isSecret,'
        'database:$isDatabase,'
        'media:$isMedia,'
        'logs:$isLog,'
        'ios_marker:$isIosMarker,'
        'part:$isPart,'
        'migration:$isMigration';
  }

  String _safeRelative(String relative) {
    if (relative.isEmpty ||
        relative.contains('\\') ||
        relative.contains('\u0000') ||
        relative
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      return '<invalid>';
    }
    return relative;
  }

  bool secretWasPromoted(String source, String keyName) {
    final db = _open();
    try {
      return db.select(
        'SELECT 1 FROM canonical_storage_secret_imports WHERE source=? AND key=?',
        [source, keyName],
      ).isNotEmpty;
    } finally {
      db.close();
    }
  }

  void recordSecretPromotion(String source, String keyName, String value) {
    final db = _open();
    try {
      db.execute(
        'INSERT OR IGNORE INTO canonical_storage_secret_imports VALUES (?, ?, ?)',
        [source, keyName, sha256.convert(utf8.encode(value)).toString()],
      );
    } finally {
      db.close();
    }
  }

  void recordMediaCounts(
    ({int recoverable, int missing, int ambiguous}) counts,
  ) {
    final db = _open();
    try {
      db.execute(
        'CREATE TABLE IF NOT EXISTS canonical_storage_media_counts (version INTEGER PRIMARY KEY, recoverable INTEGER NOT NULL, missing INTEGER NOT NULL, ambiguous INTEGER NOT NULL)',
      );
      db.execute(
        'INSERT OR REPLACE INTO canonical_storage_media_counts VALUES (?, ?, ?, ?)',
        [version, counts.recoverable, counts.missing, counts.ambiguous],
      );
    } finally {
      db.close();
    }
  }

  Future<void> deferPlatformCleanup(String keyName) async {
    if (!mutableKeys.contains(keyName)) {
      throw StateError('Unexpected platform migration source');
    }
    final value = await secrets.read(keyName);
    if (value == null) return;
    final db = _open();
    try {
      final digest = sha256.convert(utf8.encode(value)).toString();
      final previous = db.select(
        'SELECT digest FROM canonical_storage_platform_sources WHERE key=?',
        [keyName],
      ).firstOrNull;
      if (previous != null && previous['digest'] != digest) {
        throw StateError('Legacy platform source changed');
      }
      db.execute(
        'INSERT OR IGNORE INTO canonical_storage_platform_sources VALUES (?, ?, 0)',
        [keyName, digest],
      );
    } finally {
      db.close();
    }
  }

  Future<void> _checkSourceParents(File file) async {
    final managed = [root, ...historicalRoots]
        .where((directory) => file.path.startsWith('${directory.path}/'))
        .firstOrNull;
    if (managed == null) throw StateError('Unmanaged cleanup source');
    var parent = file.parent;
    while (true) {
      if (await FileSystemEntity.type(parent.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw StateError('Storage cleanup parent changed');
      }
      if (parent.path == managed.path) break;
      parent = parent.parent;
    }
  }

  String _sourceChangeDiagnostic(
    String message,
    File file,
    String kind,
    String reason,
  ) {
    final roots = [root, ...historicalRoots];
    final index = roots.indexWhere(
      (directory) => file.path.startsWith('${directory.path}/'),
    );
    final relative = index < 0
        ? ''
        : file.path.substring(roots[index].path.length + 1);
    final namespace =
        [
          'secure_storage',
          'sqlite',
          'media',
          'logs',
          'migration',
        ].where((name) => relative.startsWith('$name/')).firstOrNull ??
        'other';
    // Only fixed application filenames are exposed. Peer IDs, original media
    // names, absolute paths, digests and bytes must never reach startup UI/logs.
    final name = file.uri.pathSegments.last;
    final knownNames = {
      ...mutableKeys.map((key) => '$key.json'),
      'peerlink.group_keys.json',
      'peerlink.identity.private_key.json',
      'peerlink.account.identity.v1.json',
      'peerlink.account.identity.home.v1.json',
      'peerlink_chat.sqlite',
      'box_mutations.sqlite',
      'box_mutations.sqlite-journal',
      'box_mutations.sqlite-wal',
      'box_mutations.sqlite-shm',
      '.ios-durable-root-v2',
      '.ios-post-rollback-history-v1',
    };
    return '$message: '
        'root=${index == 0 ? 'active_root' : 'historical_root'} '
        'rootIndex=$index kind=$kind namespace=$namespace '
        'artifact=${knownNames.contains(name) ? name : 'other'} '
        'reason=$reason';
  }

  Future<void> _requireSourceDigest(
    File file,
    String kind,
    String digest,
    String message,
  ) async {
    await _checkSourceParents(file);
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    final reason = type == FileSystemEntityType.notFound
        ? 'missing_file'
        : type != FileSystemEntityType.file
        ? 'not_regular_file'
        : (await sha256.bind(file.openRead()).first).toString() != digest
        ? 'digest_mismatch'
        : null;
    if (reason != null) {
      throw StateError(_sourceChangeDiagnostic(message, file, kind, reason));
    }
  }

  Future<void> _validateSecret(File file) async {
    final name = file.uri.pathSegments.last;
    final nameKey = name.substring(0, name.length - 5);
    final value = await secrets.read(nameKey);
    final raw = await file.readAsString();
    final active = file.parent.path == '${root.path}/secure_storage';
    final metadata =
        nameKey.startsWith('peerlink.peer_identity.v1.') ||
        nameKey.startsWith('peerlink.account.identity.');
    var groupPreserved = false;
    if (nameKey == 'peerlink.group_keys' && value != null && value.isNotEmpty) {
      final historical = decodeSecretState(raw);
      final current = decodeSecretState(value);
      var missing = 0;
      var matching = 0;
      var conflicting = 0;
      for (final entry in historical.entries) {
        if (!current.containsKey(entry.key)) {
          missing++;
        } else if (CanonicalApplicationState.sameState(
          current[entry.key],
          entry.value,
        )) {
          matching++;
        } else {
          conflicting++;
        }
      }
      if (conflicting != 0 &&
          await HistoricalGroupKeyRecovery(
            secrets,
          ).preserveOlderPairs(historical, current)) {
        groupPreserved = true;
      } else if (conflicting != 0) {
        var versions = 0;
        var groups = 0;
        var other = 0;
        for (final entry in historical.entries) {
          if (!current.containsKey(entry.key) ||
              CanonicalApplicationState.sameState(
                current[entry.key],
                entry.value,
              )) {
            continue;
          }
          if (entry.key.startsWith('peerlink.group_key_version') ||
              entry.key.contains('key_versions')) {
            versions++;
          } else if (entry.key.startsWith('peerlink.group_key') ||
              entry.key.contains('group_keys')) {
            groups++;
          } else {
            other++;
          }
        }
        // Pair conflicts by the opaque group suffix. Never log that suffix.
        const keyPrefix = 'peerlink.group_key.v2.';
        const versionPrefix = 'peerlink.group_key_version.v2.';
        final keyConflicts = <String>{};
        final versionConflicts = <String>{};
        var olderVersions = 0;
        var newerVersions = 0;
        var invalidVersions = 0;
        for (final entry in historical.entries) {
          if (!current.containsKey(entry.key) ||
              CanonicalApplicationState.sameState(
                current[entry.key],
                entry.value,
              )) {
            continue;
          }
          if (entry.key.startsWith(keyPrefix)) {
            keyConflicts.add(entry.key.substring(keyPrefix.length));
          } else if (entry.key.startsWith(versionPrefix)) {
            versionConflicts.add(entry.key.substring(versionPrefix.length));
            final historicalVersion = entry.value;
            final currentVersion = current[entry.key];
            if (historicalVersion is! int ||
                currentVersion is! int ||
                historicalVersion <= 0 ||
                currentVersion <= 0) {
              invalidVersions++;
            } else if (historicalVersion < currentVersion) {
              olderVersions++;
            } else if (historicalVersion > currentVersion) {
              newerVersions++;
            }
          }
        }
        final paired = keyConflicts.intersection(versionConflicts).length;
        final unpaired = keyConflicts.union(versionConflicts).length - paired;
        throw StateError(
          'Historical group secret conflict requires explicit recovery: '
          'root=${active ? 'active_root' : 'historical_root'} '
          'missing=$missing matching=$matching conflicting=$conflicting '
          'types=version:$versions,group:$groups,other:$other '
          'pairs=$paired unpaired=$unpaired '
          'historicalVersions=older:$olderVersions,newer:$newerVersions,invalid:$invalidVersions',
        );
      }
      if (missing != 0) {
        final merged = Map<String, dynamic>.from(current);
        for (final entry in historical.entries) {
          merged.putIfAbsent(entry.key, () => entry.value);
        }
        final encoded = jsonEncode(merged);
        await secrets.write(nameKey, encoded);
        final readBack = await secrets.read(nameKey);
        if (readBack == null ||
            !CanonicalApplicationState.sameState(
              decodeSecretState(readBack),
              merged,
            )) {
          throw StateError('Historical group secret merge read-back failed');
        }
      }
      groupPreserved = true;
    }
    if (value == null ||
        value.isEmpty ||
        (!metadata && value != raw && !groupPreserved)) {
      throw StateError(
        'Historical secret requires explicit recovery: '
        'key=$nameKey '
        'root=${active ? 'active_root' : 'historical_root'} '
        'reason=${value == null
            ? 'missing_platform_secret'
            : value.isEmpty
            ? 'empty_platform_secret'
            : 'conflicting_secret_copies'}',
      );
    }
  }

  Future<void> validateAndPromote() => _observeMigration(
    DiagnosticCheckpoint.promotedDurable,
    _validateAndPromote,
  );

  Future<void> _validateAndPromote() async {
    final db = _open();
    try {
      if ([
        'canonical_promoted',
        'legacy_cleanup',
        'complete',
      ].contains(phase)) {
        return;
      }
      if (db.select('PRAGMA integrity_check').single.values.first != 'ok' ||
          db.select('PRAGMA cipher_integrity_check').isNotEmpty) {
        throw StateError('Canonical storage integrity validation failed');
      }
      for (final row in db.select(
        'SELECT source, kind, digest, evidence FROM canonical_storage_sources WHERE cleaned=0',
      )) {
        final file = File(row['source'] as String);
        if (row['kind'] == 'obsolete_evidence' && _isDiagnosticLog(file.path)) {
          continue;
        }
        final evidence = row['evidence'];
        if (evidence is List<int> &&
            sha256.convert(evidence).toString() != row['digest']) {
          throw StateError('Encrypted recovery evidence validation failed');
        }
        // Historical diagnostics can disappear from OS-purgeable roots across
        // failed launches. Their committed encrypted bytes are sufficient only
        // for absent obsolete artifacts, never authoritative state or changed files.
        final historicalSource = historicalRoots.any(
          (directory) => file.path.startsWith('${directory.path}/'),
        );
        if ((row['kind'] == 'obsolete_evidence' ||
                row['kind'] == 'validated_redundant' &&
                    file.path.endsWith('.lock') &&
                    evidence is List<int> &&
                    evidence.isEmpty) &&
            historicalSource &&
            evidence is List<int> &&
            await FileSystemEntity.type(file.path, followLinks: false) ==
                FileSystemEntityType.notFound) {
          continue;
        }
        await _requireSourceDigest(
          file,
          row['kind'] as String,
          row['digest'] as String,
          'Legacy source changed before promotion',
        );
        if (row['kind'] == 'active_state') {
          final name = file.uri.pathSegments.last;
          final manifest = db.select(
            'SELECT digest FROM application_state_sources WHERE box=?',
            [name.substring(0, name.length - 5)],
          ).firstOrNull;
          if (manifest == null || manifest['digest'] != row['digest']) {
            throw StateError('Active application source was not validated');
          }
        }
        if (row['kind'] == 'secret') await _validateSecret(file);
      }
      final snapshots = Directory('${root.path}/database/recovery');
      if (await snapshots.exists()) {
        await for (final entry in snapshots.list(followLinks: false)) {
          if (entry is! File || !entry.path.endsWith('.sqlite')) {
            throw StateError('Unknown database recovery artifact');
          }
          final snapshot = sqlite3.open(entry.path, mode: OpenMode.readOnly);
          try {
            CanonicalDatabase.configure(snapshot, key);
            if (snapshot.select('PRAGMA integrity_check').single.values.first !=
                    'ok' ||
                snapshot.select('PRAGMA cipher_integrity_check').isNotEmpty) {
              throw StateError('Database recovery validation failed');
            }
          } finally {
            snapshot.close();
          }
        }
      }
      // Single durable publication point for the cohesive upgrade.
      _phase(db, 'canonical_promoted');
      onPhase?.call('canonical_promoted');
    } finally {
      db.close();
    }
  }

  /// Temporary snapshots are retired only after their rows have an equivalent
  /// in the canonical graph. The existing source kind records this checkpoint
  /// before media paths are rewritten, so an interrupted import is not replayed.
  Future<void> validateImportedSources(CanonicalApplicationState? state) async {
    final db = _open();
    try {
      for (final row in db.select(
        "SELECT source, kind, evidence FROM canonical_storage_sources "
        "WHERE kind IN ('database', 'state_evidence', 'obsolete_evidence')",
      )) {
        final kind = row['kind'];
        if (state == null && kind != 'database') continue;
        final source = row['source'] as String;
        if (_isDiagnosticLog(source)) continue;
        if (kind == 'database') {
          final legacy = sqlite3.open(source, mode: OpenMode.readOnly);
          try {
            for (final table in legacy.select(
              "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
            )) {
              final name = table['name'] as String;
              if (db.select(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
                [name],
              ).isEmpty) {
                throw StateError('Historical database has unmigrated tables');
              }
              final quoted = '"${name.replaceAll('"', '""')}"';
              final columns = legacy
                  .select('PRAGMA table_info($quoted)')
                  .map((column) => column['name'] as String)
                  .where(
                    (column) => !(name == 'chat_messages' && column == 'id'),
                  )
                  .toList();
              final statement = legacy.prepare('SELECT * FROM $quoted');
              try {
                final cursor = statement.selectCursor();
                while (cursor.moveNext()) {
                  final record = cursor.current;
                  final condition = columns
                      .map((column) => '"${column.replaceAll('"', '""')}" IS ?')
                      .join(' AND ');
                  if (db
                      .select(
                        'SELECT 1 FROM $quoted WHERE $condition LIMIT 1',
                        columns.map((column) => record[column]).toList(),
                      )
                      .isEmpty) {
                    if (_isQuarantinedMessageRow(db, name, record)) continue;
                    throw StateError(
                      'Historical database has unmigrated records',
                    );
                  }
                }
              } finally {
                statement.close();
              }
            }
          } finally {
            legacy.close();
          }
        } else if (kind == 'state_evidence') {
          final name = File(source).uri.pathSegments.last;
          final key = name.substring(0, name.length - 5);
          if (!mutableKeys.contains(key)) {
            throw StateError('Historical state requires domain recovery');
          }
          final canonical = await state!.readBox(key);
          final evidence = utf8.decode(row['evidence'] as List<int>);
          if (canonical == null ||
              !CanonicalApplicationState.sameState(
                key == 'peerlink.storage_maintenance.version'
                    ? canonical
                    : jsonDecode(canonical),
                key == 'peerlink.storage_maintenance.version'
                    ? evidence
                    : jsonDecode(evidence),
              )) {
            throw StateError('Historical state has unmigrated records');
          }
        } else {
          final evidence = row['evidence'] as List<int>?;
          final name = File(source).uri.pathSegments.last;
          final rootMarker =
              const {
                '.ios-durable-root-v1',
                '.ios-durable-root-v2',
              }.contains(name) &&
              evidence != null &&
              utf8.decode(evidence) == '1';
          final reconciliation =
              name == '.ios-media-reconciliation-v1' &&
              evidence != null &&
              _isReconciliationMarker(evidence);
          // Empty legacy locks carry no user data. Other unique artifacts need
          // explicit classification, not a permanent encrypted recovery archive.
          if (!rootMarker &&
              !reconciliation &&
              (evidence == null ||
                  evidence.isNotEmpty ||
                  !source.endsWith('.lock'))) {
            throw StateError('Legacy artifact requires classification');
          }
        }
        db.execute(
          "UPDATE canonical_storage_sources SET kind=? WHERE source=?",
          [
            kind == 'database' ? 'validated_database' : 'validated_redundant',
            source,
          ],
        );
      }
    } finally {
      db.close();
    }
  }

  /// Foreground-only tolerant upgrade: invalid message JSON is retained in
  /// SQLCipher but excluded from live queries. Infrastructure errors propagate.
  void quarantineMalformedMessageRows() {
    final db = _open();
    var skipped = 0;
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute(
          'CREATE TABLE IF NOT EXISTS canonical_migration_skipped_content ('
          'source_table TEXT NOT NULL, record_json TEXT NOT NULL, '
          'PRIMARY KEY(source_table, record_json))',
        );
        for (final table in [
          ('chat_messages', 'payload_json'),
          ('chat_summaries', 'last_message_json'),
        ]) {
          final invalid = db.select(
            'SELECT * FROM ${table.$1} WHERE ${table.$2} IS NOT NULL AND '
            "CASE WHEN json_valid(${table.$2})=0 THEN 1 ELSE json_type(${table.$2})!='object' END",
          );
          if (invalid.isEmpty) continue;
          if (table.$1 == 'chat_messages') {
            // Historical trigger bodies use json_extract(OLD.payload_json).
            // No consumers are admitted; media.initialize reinstalls them.
            for (final operation in ['insert', 'update', 'delete']) {
              db.execute('DROP TRIGGER IF EXISTS media_attachment_$operation');
            }
          }
          for (final row in invalid) {
            db.execute(
              'INSERT OR IGNORE INTO canonical_migration_skipped_content VALUES (?, ?)',
              [table.$1, _messageRowEvidence(table.$1, row)],
            );
            if (table.$1 == 'chat_messages') {
              db.execute('DELETE FROM chat_messages WHERE id=?', [row['id']]);
            } else {
              db.execute(
                'UPDATE chat_summaries SET last_message_json=NULL WHERE peer_id=?',
                [row['peer_id']],
              );
            }
            skipped++;
          }
        }
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      db.close();
    }
    if (skipped > 0) {
      diagnosticContext.event(
        DiagnosticEventCode.migrationRecovery,
        DiagnosticComponent.storage,
        DiagnosticStage.recovery,
        DiagnosticResult.success,
        reason: DiagnosticReason.migrationRecordSkipped,
        checkpoint: DiagnosticCheckpoint.storageChatOpen,
        count: skipped,
        level: DiagnosticLevel.warn,
      );
    }
  }

  String _messageRowEvidence(String table, Map<String, Object?> row) {
    final columns =
        row.keys
            .where((column) => table != 'chat_messages' || column != 'id')
            .toList()
          ..sort();
    return jsonEncode({for (final column in columns) column: row[column]});
  }

  bool _isQuarantinedMessageRow(
    Database db,
    String table,
    Map<String, Object?> row,
  ) {
    if (table != 'chat_messages' && table != 'chat_summaries') return false;
    if (db
        .select(
          "SELECT 1 FROM sqlite_master WHERE name='canonical_migration_skipped_content'",
        )
        .isEmpty) {
      return false;
    }
    return db.select(
      'SELECT 1 FROM canonical_migration_skipped_content WHERE source_table=? AND record_json=?',
      [table, _messageRowEvidence(table, row)],
    ).isNotEmpty;
  }

  bool _isReconciliationMarker(List<int> bytes) {
    try {
      final value = jsonDecode(utf8.decode(bytes));
      return value is Map &&
          value.values.every((v) => v is int && v >= 0) &&
          value.keys.every(
            const {
              'copiedFiles',
              'copiedBytes',
              'duplicateFiles',
              'conflictingFiles',
              'skippedLinks',
              'skippedPartialFiles',
              'recoveredPickedOriginals',
              'mediaMessages',
              'alreadyCanonicalMessages',
              'missingMessages',
              'repairedMessages',
              'repairedSummaries',
              'ambiguousMessages',
            }.contains,
          );
    } on FormatException {
      return false;
    }
  }

  Future<void> cleanup({Directory? activeMediaRuntime}) =>
      _observeMigration(DiagnosticCheckpoint.completeDurable, () async {
        await _cleanup(activeMediaRuntime: activeMediaRuntime);
        diagnosticContext.event(
          DiagnosticEventCode.migrationCompleted,
          DiagnosticComponent.storage,
          DiagnosticStage.completion,
          DiagnosticResult.success,
        );
      });

  Future<void> _cleanup({Directory? activeMediaRuntime}) async {
    final db = _open();
    try {
      if (phase == 'complete') return;
      if (db.select('PRAGMA integrity_check').single.values.first != 'ok' ||
          db.select('PRAGMA cipher_integrity_check').isNotEmpty) {
        throw StateError('Canonical cleanup integrity validation failed');
      }
      if (!['canonical_promoted', 'legacy_cleanup'].contains(phase)) {
        throw StateError('Canonical cleanup requires promotion');
      }
      _retireDiagnosticGates(db);
      _phase(db, 'legacy_cleanup');
      onPhase?.call('legacy_cleanup');
      for (final row in db.select(
        'SELECT key, digest FROM canonical_storage_platform_sources WHERE cleaned=0',
      )) {
        final keyName = row['key'] as String;
        final value = await secrets.read(keyName);
        if (value != null) {
          if (sha256.convert(utf8.encode(value)).toString() != row['digest']) {
            throw StateError('Legacy platform source changed during cleanup');
          }
          await secrets.delete(keyName);
          if (await secrets.read(keyName) != null) {
            throw StateError('Legacy platform cleanup failed');
          }
        }
        db.execute(
          'UPDATE canonical_storage_platform_sources SET cleaned=1 WHERE key=?',
          [keyName],
        );
      }
      final sources = db.select(
        'SELECT source, kind, digest, evidence FROM canonical_storage_sources WHERE cleaned=0 ORDER BY CASE WHEN kind=\'database\' THEN 1 ELSE 0 END, source DESC',
      );
      var cleaned = 0;
      onProgress?.call(
        StorageMigrationProgress(
          StorageMigrationStage.cleanup,
          total: sources.length,
        ),
      );
      for (final row in sources) {
        final file = File(row['source'] as String);
        if (await file.exists()) {
          await _requireSourceDigest(
            file,
            row['kind'] as String,
            row['digest'] as String,
            'Legacy source changed during cleanup',
          );
          if (row['kind'] == 'secret') await _validateSecret(file);
          if (const {
            'database',
            'state_evidence',
            'obsolete_evidence',
          }.contains(row['kind'])) {
            throw StateError('Unvalidated legacy source blocks cleanup');
          }
          final evidence = row['evidence'];
          if (evidence is List<int> &&
              sha256.convert(evidence).toString() != row['digest']) {
            throw StateError('Cleanup recovery evidence validation failed');
          }
          if (file.path.endsWith('/sqlite/peerlink_chat.sqlite')) {
            for (final suffix in ['-wal', '-shm', '-journal']) {
              final sidecar = File('${file.path}$suffix');
              if (await sidecar.exists()) await sidecar.delete();
            }
          }
          await file.delete();
          onPhase?.call('source_deleted');
        }
        db.execute(
          'UPDATE canonical_storage_sources SET cleaned=1 WHERE source=?',
          [file.path],
        );
        onProgress?.call(
          StorageMigrationProgress(
            StorageMigrationStage.cleanup,
            completed: ++cleaned,
            total: sources.length,
          ),
        );
      }
      for (final directory in [
        Directory('${root.path}/sqlite'),
        ...historicalRoots,
      ]) {
        if (!await directory.exists()) continue;
        final children = <Directory>[];
        await for (final entry in _migrationEntries(directory)) {
          if (_isDiagnosticLog('${entry.path}/') ||
              entry.path == '${directory.path}/logs') {
            continue;
          }
          if (entry is Directory) {
            children.add(entry);
          } else {
            throw StateError('Unaccounted legacy plaintext blocks completion');
          }
        }
        children.sort((a, b) => b.path.length.compareTo(a.path.length));
        for (final child in children) {
          if (await child.list().isEmpty) await child.delete();
        }
        if (await directory.list().isEmpty) await directory.delete();
      }
      if (db
          .select('SELECT 1 FROM media_legacy_sources WHERE cleaned=0 LIMIT 1')
          .isNotEmpty) {
        throw StateError('Canonical media cleanup is incomplete');
      }
      await _removeRecoverySnapshots(db);
      await _requireZeroLegacy(db, activeMediaRuntime);
      // Recovery bytes have no lifetime beyond validated domain import/cleanup.
      db.execute('UPDATE canonical_storage_sources SET evidence=NULL');
      onPhase?.call('before_complete');
      _phase(db, 'complete');
      onPhase?.call('complete');
    } finally {
      db.close();
    }
  }

  Future<void> _removeRecoverySnapshots(Database db) async {
    if (db
        .select(
          "SELECT 1 FROM canonical_storage_sources WHERE kind='database' LIMIT 1",
        )
        .isNotEmpty) {
      throw StateError('Unvalidated database snapshot blocks cleanup');
    }
    final directory = Directory('${root.path}/database/recovery');
    if (!await directory.exists()) return;
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! File ||
          !RegExp(r'/source-\d+\.sqlite$').hasMatch(entry.path)) {
        throw StateError('Unknown database recovery artifact');
      }
      final index = int.parse(
        RegExp(r'source-(\d+)\.sqlite$').firstMatch(entry.path)!.group(1)!,
      );
      final paths = [
        for (final source in historicalRoots)
          '${source.path}/sqlite/peerlink_chat.sqlite',
        '${root.path}/sqlite/peerlink_chat.sqlite',
      ];
      if (index >= paths.length ||
          db.select(
            "SELECT 1 FROM canonical_storage_sources WHERE source=? AND kind='validated_database'",
            [paths[index]],
          ).isEmpty) {
        throw StateError('Database recovery lacks validated source ownership');
      }
      // Each snapshot was authenticated before promotion; no legacy connection
      // remains open here. Refuse orphan sidecars or unexpected files.
      final snapshot = sqlite3.open(entry.path, mode: OpenMode.readOnly);
      try {
        CanonicalDatabase.configure(snapshot, key);
        if (snapshot.select('PRAGMA integrity_check').single.values.first !=
                'ok' ||
            snapshot.select('PRAGMA cipher_integrity_check').isNotEmpty) {
          throw StateError('Database recovery integrity failure');
        }
      } finally {
        snapshot.close();
      }
      await entry.delete();
      onPhase?.call('recovery_snapshot_deleted');
    }
    await directory.delete();
  }

  Future<void> _requireZeroLegacy(
    Database db,
    Directory? activeMediaRuntime,
  ) async {
    if (db
            .select(
              'SELECT 1 FROM canonical_storage_sources WHERE cleaned=0 LIMIT 1',
            )
            .isNotEmpty ||
        db
            .select(
              'SELECT 1 FROM canonical_storage_platform_sources WHERE cleaned=0 LIMIT 1',
            )
            .isNotEmpty) {
      throw StateError('Legacy cleanup journal is incomplete');
    }
    for (final directory in [
      root,
      ...historicalRoots,
      for (final source in [root, ...historicalRoots])
        ?_legacyPickerRoot(source),
    ]) {
      if (!await directory.exists()) continue;
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          ([root, ...historicalRoots].any(
                (source) => directory.path == _legacyPickerRoot(source)?.path,
              ) &&
              await FileSystemEntity.type(
                    directory.parent.path,
                    followLinks: false,
                  ) !=
                  FileSystemEntityType.directory)) {
        throw StateError('Legacy cleanup root ownership changed');
      }
      final children = <Directory>[];
      await for (final entry in _migrationEntries(directory)) {
        if (activeMediaRuntime != null &&
            (entry.path == activeMediaRuntime.path ||
                entry.path.startsWith('${activeMediaRuntime.path}/'))) {
          continue;
        }
        final relative = entry.path.substring(directory.path.length + 1);
        if (directory.path == root.path &&
            relative.startsWith('media/objects/')) {
          if (entry is Directory) continue;
          if (entry is! File ||
              db.select(
                "SELECT 1 FROM media_objects WHERE ? = 'media/objects/' || substr(id,1,2) || '/' || id || '.plm' LIMIT 1",
                [relative],
              ).isEmpty) {
            throw StateError(
              'Unaccounted canonical media stage blocks completion',
            );
          }
          continue;
        }
        if (directory.path == root.path &&
            (relative == 'database' ||
                const {
                  'database/peerlink.sqlite',
                  'database/peerlink.sqlite-wal',
                  'database/peerlink.sqlite-shm',
                  'database/peerlink.sqlite-journal',
                  'migration',
                  CanonicalDatabase.readinessMarker,
                  nativeReadinessPath,
                  '$nativeReadinessPath.tmp',
                }.contains(relative) ||
                relative == 'media/objects' ||
                relative.startsWith('secure_storage/box_mutations.sqlite'))) {
          continue;
        }
        if (entry is Directory) {
          children.add(entry);
        } else {
          throw StateError('Unaccounted legacy source blocks completion');
        }
      }
      children.sort((a, b) => b.path.length.compareTo(a.path.length));
      for (final child in children) {
        if (await child.list(followLinks: false).isEmpty) await child.delete();
      }
      if (directory.path != root.path &&
          await directory.list(followLinks: false).isEmpty) {
        await directory.delete();
      }
    }
  }
}
