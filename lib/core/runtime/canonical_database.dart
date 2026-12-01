// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:sqlite3/sqlite3.dart';

import '../security/secret_store.dart';
import 'application_persistence.dart';
import 'app_file_logger.dart';
import 'structured_diagnostic.dart';

/// Keep the typed cause while discarding SQL text, parameters and native errors.
final class _CanonicalDatabaseExportFailure extends StateError
    implements DiagnosticFailure {
  _CanonicalDatabaseExportFailure(this.diagnosticReason)
    : super('Canonical database export failed');
  @override
  final DiagnosticReason diagnosticReason;
}

/// Physical database/key owner. Feature repositories retain their domain APIs.
/// The existing cross-isolate writer lease serializes key creation/promotion.
class CanonicalDatabase {
  const CanonicalDatabase._();

  static const keyName = 'peerlink.database.key.v1';
  static const relativePath = 'database/peerlink.sqlite';
  static const readinessMarker = 'migration/canonical-database-v1';

  /// Diagnostic connection only: never prepare, migrate, checkpoint or create.
  /// Immutable SQLite cannot safely include a live WAL. The caller must use a
  /// quiescent source and keep this connection within its bounded worker.
  static Database openForAttestation({
    required Directory root,
    required String key,
    required int maxBytes,
  }) {
    Database? db;
    try {
      // OS-provided roots can use /var aliases on Apple platforms. Resolve the
      // trusted root once, then reject links below that boundary.
      final resolvedRoot = root.resolveSymbolicLinksSync();
      final file = File('$resolvedRoot/$relativePath');
      if (file.resolveSymbolicLinksSync() != file.absolute.path ||
          file.lengthSync() > maxBytes) {
        throw StateError('Canonical attestation source unavailable');
      }
      requireNoAttestationSidecars(file);
      final marker = File('$resolvedRoot/$readinessMarker');
      if (!marker.existsSync() ||
          marker.lengthSync() != 8 ||
          marker.readAsStringSync() != 'complete') {
        throw StateError('Canonical attestation readiness unavailable');
      }
      db = sqlite3.open(
        '${file.absolute.uri}?immutable=1&mode=ro',
        uri: true,
        mode: OpenMode.readOnly,
      );
      configure(db, key);
      db.execute('PRAGMA query_only=ON');
      db.execute('PRAGMA cache_size=-2048');
      _validateIntegrity(db);
      return db;
    } catch (_) {
      db?.close();
      throw StateError('Canonical attestation database unavailable');
    }
  }

  static void requireNoAttestationSidecars(File file) {
    for (final suffix in ['-wal', '-shm', '-journal', '.stage']) {
      if (FileSystemEntity.typeSync(
            '${file.path}$suffix',
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw StateError('Canonical attestation requires quiescence');
      }
    }
  }

  /// Runtime admission under a native SH lifetime lease. SQLite owns WAL/SHM
  /// coordination; recovery/staging artifacts and links are never admitted.
  static void requireLiveAdmissionFiles(
    Directory root, {
    required int maxBytes,
  }) {
    final canonical = root.resolveSymbolicLinksSync();
    for (final relative in [relativePath, readinessMarker]) {
      final file = File('$canonical/$relative');
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          file.resolveSymbolicLinksSync() != file.path) {
        throw _CanonicalDatabaseExportFailure(
          DiagnosticReason.invalidCanonicalRoot,
        );
      }
    }
    final file = File('$canonical/$relativePath');
    if (file.lengthSync() > maxBytes) {
      throw _CanonicalDatabaseExportFailure(DiagnosticReason.migrationDeferred);
    }
    final marker = File('$canonical/$readinessMarker');
    if (marker.lengthSync() != 8 || marker.readAsStringSync() != 'complete') {
      throw _CanonicalDatabaseExportFailure(
        DiagnosticReason.nativeReadinessMissing,
      );
    }
    for (final suffix in ['-journal', '.stage', '-wal', '-shm']) {
      final sidecar = File('${file.path}$suffix');
      final type = FileSystemEntity.typeSync(sidecar.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.file ||
          sidecar.resolveSymbolicLinksSync() != sidecar.path) {
        throw _CanonicalDatabaseExportFailure(
          DiagnosticReason.invalidCanonicalRoot,
        );
      }
      if (suffix == '-journal' ||
          suffix == '.stage' ||
          sidecar.lengthSync() > maxBytes) {
        throw _CanonicalDatabaseExportFailure(
          DiagnosticReason.migrationDeferred,
        );
      }
      if (suffix == '-wal' && sidecar.lengthSync() != 0) {
        final handle = sidecar.openSync();
        try {
          final header = handle.readSync(32);
          if (header.length != 32 ||
              header[0] != 0x37 ||
              header[1] != 0x7f ||
              header[2] != 0x06 ||
              (header[3] != 0x82 && header[3] != 0x83)) {
            throw _CanonicalDatabaseExportFailure(
              DiagnosticReason.integrityFailure,
            );
          }
        } finally {
          handle.closeSync();
        }
      }
    }
  }

  /// A query-only, WAL-aware snapshot, distinct from immutable operator proof.
  /// The caller closes it before opening bounded writers. No migration,
  /// checkpoint, journal-mode change or source copy is performed here.
  static Database openForLiveAdmission({
    required Directory root,
    required String key,
    required int maxBytes,
  }) {
    requireLiveAdmissionFiles(root, maxBytes: maxBytes);
    Database? db;
    try {
      db = sqlite3.open(
        '${root.resolveSymbolicLinksSync()}/$relativePath',
        mode: OpenMode.readOnly,
      );
      db.execute('PRAGMA busy_timeout=0');
      configure(db, key);
      db.execute('PRAGMA query_only=ON');
      db.execute('PRAGMA cache_size=-2048');
      db.execute('BEGIN');
      _validateIntegrity(db);
      return db;
    } catch (error) {
      db?.close();
      final reason = classifyDiagnosticError(error);
      throw _CanonicalDatabaseExportFailure(
        reason == DiagnosticReason.unclassifiedError ||
                (error is StateError &&
                    error.message == 'Canonical database could not be unlocked')
            ? DiagnosticReason.authenticationFailure
            : reason,
      );
    }
  }

  static Future<String> prepare({
    required Directory root,
    required SecretStore secrets,
    required bool foreground,
    List<String> historicalDatabasePaths = const [],
    String? legacyDatabasePath,
    bool deferCleanup = false,
  }) => AppFileLogger.context.trace(
    DiagnosticEventCode.storageOpen,
    DiagnosticComponent.storage,
    DiagnosticStage.admission,
    () => ApplicationPersistence.withMutationLock('canonical_database', () async {
      final target = File('${root.path}/$relativePath');
      final stage = File('${target.path}.stage');
      final marker = File('${root.path}/$readinessMarker');
      // Sidecars can contain the only committed bytes after a partial filesystem
      // restore. They are not disposable evidence of an empty/fresh installation.
      _requireMainDatabase(target);
      _requireMainDatabase(File('${root.path}/sqlite/peerlink_chat.sqlite'));
      if (legacyDatabasePath != null) {
        _requireMainDatabase(File(legacyDatabasePath));
      }
      for (final (index, path) in historicalDatabasePaths.indexed) {
        _requireMainDatabase(File(path));
        _requireMainDatabase(
          File('${root.path}/database/recovery/source-$index.sqlite'),
        );
      }
      if (await marker.exists() && !await target.exists()) {
        throw StateError('Promoted canonical database is missing');
      }
      if (!foreground &&
          (!await marker.exists() ||
              await marker.readAsString() != 'complete')) {
        throw StateError('Canonical database requires foreground completion');
      }
      var key = await AppFileLogger.context.trace(
        DiagnosticEventCode.storageKey,
        DiagnosticComponent.storage,
        DiagnosticStage.keychain,
        () => secrets.read(keyName),
        classify: (_) => DiagnosticReason.keychainUnavailable,
      );
      if (key == null) {
        if (!foreground || await target.exists() || await stage.exists()) {
          throw StateError('Canonical database key is unavailable');
        }
        final random = Random.secure();
        key = List.generate(
          32,
          (_) => random.nextInt(256),
        ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
        await secrets.write(keyName, key);
        if (await secrets.read(keyName) != key) {
          throw StateError('Canonical database key validation failed');
        }
      }
      validateKey(key);
      final resolvedKey = key;
      await _prepareDatabases(
        root,
        resolvedKey,
        foreground,
        historicalDatabasePaths,
        deferCleanup,
        legacyDatabasePath,
      );
      return key;
    }),
  );

  // Keep plugin-backed SecretStore and its async state out of the worker's
  // closure context. Only physical preparation inputs cross this boundary.
  static Future<void> _prepareDatabases(
    Directory root,
    String resolvedKey,
    bool foreground,
    List<String> historicalDatabasePaths,
    bool deferCleanup,
    String? legacyDatabasePath,
  ) => Isolate.run(() {
    _prepareSync(
      root,
      resolvedKey,
      foreground,
      legacySource: legacyDatabasePath == null
          ? null
          : File(legacyDatabasePath),
      deferCleanup: deferCleanup,
    );
    for (var index = 0; index < historicalDatabasePaths.length; index++) {
      if (historicalDatabasePaths[index] == legacyDatabasePath) continue;
      final source = File(historicalDatabasePaths[index]);
      if (!_databaseArtifactsExist(source)) continue;
      if (!foreground) {
        throw StateError('Historical database requires foreground encryption');
      }
      // Preserve recovery evidence as ciphertext, never as a plaintext backup.
      // These snapshots are not active connections or feature authorities.
      final archive = File(
        '${root.path}/database/recovery/source-$index.sqlite',
      );
      if (archive.existsSync()) {
        final stored = sqlite3.open(archive.path, mode: OpenMode.readOnly);
        try {
          configure(stored, resolvedKey);
          _validateIntegrity(stored);
          if (source.existsSync()) {
            final legacy = sqlite3.open(source.path, mode: OpenMode.readOnly);
            try {
              _validateCopy(legacy, stored);
            } finally {
              legacy.close();
            }
          }
        } finally {
          stored.close();
        }
        if (!deferCleanup) _removeDatabase(source);
      } else {
        if (!source.existsSync()) {
          throw StateError('Historical database source is incomplete');
        }
        _prepareSync(
          root,
          resolvedKey,
          true,
          legacySource: source,
          targetOverride: archive,
          deferCleanup: deferCleanup,
        );
      }
    }
    if (foreground) _writeMarker(root, 'complete');
  });

  static void validateKey(String key) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
      throw StateError('Invalid canonical database key');
    }
  }

  /// Called before any schema access on every Drift/native connection.
  static void configure(Database database, String key) {
    validateKey(key);
    if (database.select('PRAGMA cipher_version').isEmpty) {
      throw StateError('Encrypted SQLite provider is unavailable');
    }
    try {
      database.execute('PRAGMA key = "x\'$key\'"');
      database.execute('PRAGMA cipher_compatibility = 4');
      database.execute('PRAGMA temp_store = MEMORY');
      _validateSchemaAccess(database);
    } on SqliteException catch (error) {
      // Never propagate native exceptions: they can contain key-setting SQL.
      if (error.resultCode == 5 || error.resultCode == 6) {
        throw StateError('Canonical database schema is busy');
      }
      throw StateError('Canonical database could not be unlocked');
    } catch (_) {
      throw StateError('Canonical database could not be unlocked');
    }
  }

  static void _validateSchemaAccess(Database database) {
    database.select('SELECT count(*) FROM sqlite_master');
  }

  /// The caller is on the Runner isolate. Retry only the read-only schema
  /// validation, never a mutation or a key change, and yield between attempts.
  static Future<void> configureWithRetry(Database database, String key) async {
    validateKey(key);
    if (database.select('PRAGMA cipher_version').isEmpty) {
      throw StateError('Encrypted SQLite provider is unavailable');
    }
    try {
      database.execute('PRAGMA key = "x\'$key\'"');
      database.execute('PRAGMA cipher_compatibility = 4');
      database.execute('PRAGMA temp_store = MEMORY');
      final wait = Stopwatch()..start();
      while (true) {
        try {
          _validateSchemaAccess(database);
          return;
        } on SqliteException catch (error) {
          if (error.resultCode != 5 && error.resultCode != 6) rethrow;
          if (wait.elapsed >= const Duration(milliseconds: 750)) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }
    } on SqliteException catch (error) {
      if (error.resultCode == 5 || error.resultCode == 6) {
        throw StateError('Canonical database schema is busy');
      }
      throw StateError('Canonical database could not be unlocked');
    } catch (_) {
      throw StateError('Canonical database could not be unlocked');
    }
  }

  static void _prepareSync(
    Directory root,
    String key,
    bool foreground, {
    File? legacySource,
    File? targetOverride,
    bool deferCleanup = false,
  }) {
    final target = targetOverride ?? File('${root.path}/$relativePath');
    final source =
        legacySource ?? File('${root.path}/sqlite/peerlink_chat.sqlite');
    final stage = File('${target.path}.stage');
    _requireMainDatabase(target);
    _requireMainDatabase(source);
    if (target.existsSync()) {
      if (!foreground && _databaseArtifactsExist(source)) {
        throw StateError('Canonical database requires foreground cleanup');
      }
      final database = sqlite3.open(target.path, mode: OpenMode.readOnly);
      try {
        configure(database, key);
        // Foreground resumes cleanup after a crash between rename and deletion.
        if (foreground && !deferCleanup && source.existsSync()) {
          final legacy = sqlite3.open(source.path, mode: OpenMode.readOnly);
          try {
            _validateCopy(legacy, database);
          } finally {
            legacy.close();
          }
        }
      } finally {
        database.close();
      }
      if (foreground) {
        if (!deferCleanup) _removeDatabase(source);
        _removeDatabase(stage);
      }
      return;
    }
    if (!foreground) {
      throw StateError('Canonical database requires foreground migration');
    }
    target.parent.createSync(recursive: true);
    // An incomplete stage is never authoritative; source is still untouched.
    _removeDatabase(stage);
    final legacy = source.existsSync() ? sqlite3.open(source.path) : null;
    try {
      if (legacy != null) {
        legacy.execute('PRAGMA busy_timeout = 5000');
        legacy.execute('PRAGMA temp_store = MEMORY');
        if (legacy.select('PRAGMA integrity_check').single.values.first !=
            'ok') {
          throw StateError('Legacy database integrity validation failed');
        }
        legacy.execute('BEGIN IMMEDIATE');
        try {
          // Bind both path and raw key; export errors cannot expose key SQL.
          legacy.execute('ATTACH DATABASE ? AS encrypted KEY ?', [
            stage.path,
            "x'$key'",
          ]);
          legacy.select("SELECT sqlcipher_export('encrypted')");
          final version = legacy
              .select('PRAGMA user_version')
              .single
              .values
              .first;
          legacy.execute('PRAGMA encrypted.user_version = $version');
          legacy.execute('COMMIT');
          legacy.execute('DETACH DATABASE encrypted');
          // A restart during sidecar deletion must still have a complete main
          // source to validate. Refuse promotion while a legacy reader prevents
          // a full checkpoint; never delete the only committed WAL bytes.
          final checkpoint = legacy.select('PRAGMA wal_checkpoint(TRUNCATE)');
          if (checkpoint.single.values.first != 0) {
            throw StateError('Legacy database checkpoint is busy');
          }
        } catch (error) {
          if (!legacy.autocommit) legacy.execute('ROLLBACK');
          throw _CanonicalDatabaseExportFailure(classifyDiagnosticError(error));
        }
      } else {
        final fresh = sqlite3.open(stage.path);
        try {
          configure(fresh, key);
          // Force an encrypted database header even before Drift creates tables.
          fresh.execute('PRAGMA user_version = 0');
        } finally {
          fresh.close();
        }
      }
      final encrypted = sqlite3.open(stage.path, mode: OpenMode.readOnly);
      try {
        configure(encrypted, key);
        _validateIntegrity(encrypted);
        if (legacy != null) _validateCopy(legacy, encrypted);
      } finally {
        encrypted.close();
      }
      // Stage is fully closed, validated and encrypted before atomic promotion.
      stage.renameSync(target.path);
      if (targetOverride == null) _writeMarker(root, 'promoted');
    } finally {
      legacy?.close();
    }
    if (!deferCleanup) _removeDatabase(source);
  }

  static void _writeMarker(Directory root, String value) {
    final marker = File('${root.path}/$readinessMarker');
    marker.parent.createSync(recursive: true);
    final temporary = File('${marker.path}.tmp');
    temporary.writeAsStringSync(value, flush: true);
    temporary.renameSync(marker.path);
  }

  static void _validateIntegrity(Database database) {
    if (database.select('PRAGMA integrity_check').single.values.first != 'ok' ||
        database.select('PRAGMA cipher_integrity_check').isNotEmpty) {
      throw StateError('Canonical database integrity validation failed');
    }
  }

  /// Relocation compares the entire canonical schema and every domain row.
  /// Only the relocation owner's own checkpoint may differ after promotion.
  static void verifyRelocatedCopy(Database source, Database target) =>
      _validateCopy(source, target, relocation: true);

  static void _validateCopy(
    Database source,
    Database target, {
    bool relocation = false,
  }) {
    _validateIntegrity(target);
    final schema = source.select(
      "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name",
    );
    final copied = target.select(
      "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name",
    );
    if (!_equal(schema.rows, copied.rows) ||
        !_equal(
          source.select('PRAGMA user_version').rows,
          target.select('PRAGMA user_version').rows,
        )) {
      throw StateError('Canonical database schema validation failed');
    }
    for (final row in schema.where((row) => row['type'] == 'table')) {
      if (relocation && row['name'] == 'canonical_shared_relocation') continue;
      final table = (row['name'] as String).replaceAll('"', '""');
      // Stream ordered rows with bounded memory, including blobs and IDs.
      final left = source.prepare('SELECT * FROM "$table" ORDER BY rowid');
      final right = target.prepare('SELECT * FROM "$table" ORDER BY rowid');
      try {
        final a = left.selectCursor();
        final b = right.selectCursor();
        while (a.moveNext()) {
          if (!b.moveNext() ||
              !_equal(a.current.values.toList(), b.current.values.toList())) {
            throw StateError('Canonical database row validation failed');
          }
        }
        if (b.moveNext()) {
          throw StateError('Canonical database row count validation failed');
        }
      } finally {
        left.close();
        right.close();
      }
    }
  }

  static bool _equal(Object? a, Object? b) {
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_equal(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  static void _removeDatabase(File file) {
    for (final suffix in ['-wal', '-shm', '-journal', '']) {
      final entry = File('${file.path}$suffix');
      if (entry.existsSync()) entry.deleteSync();
    }
  }

  static bool _databaseArtifactsExist(File file) => [
    '',
    '-wal',
    '-shm',
    '-journal',
  ].any((suffix) => File('${file.path}$suffix').existsSync());

  static void _requireMainDatabase(File file) {
    if (!file.existsSync() && _databaseArtifactsExist(file)) {
      throw StateError('Database sidecars require explicit recovery');
    }
  }
}
