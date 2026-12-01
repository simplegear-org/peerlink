// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../messaging/inbound_execution.dart';
import '../platform/ios_storage_execution_guard.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:crypto/crypto.dart';
import 'canonical_database.dart';

class _MutationLease {
  _MutationLease(this.path);
  final String path;
  bool active = true;
}

/// Existing bootstrap cross-isolate lease. Stores no application data.
class ApplicationPersistence {
  static Directory? _fileStorageDirectory;
  static bool _initialized = false;
  static final Map<String, Future<void>> _inProcessBoxLocks = {};
  static final Map<int, Stopwatch> _activeWriterLeases = {};
  static int _nextWriterLease = 0;

  /// Runner-local observation only. Other isolates have separate snapshots.
  static int get activeWriterLeaseCount => _activeWriterLeases.length;

  static Duration get oldestWriterLeaseAge {
    if (_activeWriterLeases.isEmpty) return Duration.zero;
    return _activeWriterLeases.values
        .map((watch) => watch.elapsed)
        .reduce((a, b) => a > b ? a : b);
  }

  // Bootstrap lease only. Mutable state is unavailable until openCanonical.
  static Future<void> initialize({required Directory directory}) async {
    if (_initialized) return;
    await directory.create(recursive: true);
    _fileStorageDirectory = directory;
    _initialized = true;
  }

  static void resetForTesting() {
    _fileStorageDirectory = null;
    _initialized = false;
    _inProcessBoxLocks.clear();
    _activeWriterLeases.clear();
    _nextWriterLease = 0;
  }

  static Future<void> close({required Directory directory}) async {
    if (_fileStorageDirectory?.path != directory.path) return;
    await Future.wait(_inProcessBoxLocks.values.toList());
    resetForTesting();
  }

  static Future<T> withMutationLock<T>(
    String key,
    Future<T> Function() operation,
  ) async {
    final directory = _fileStorageDirectory;
    final inherited = Zone.current[#peerlinkMutationLease];
    if (inherited is _MutationLease &&
        inherited.active &&
        inherited.path == directory?.path) {
      InboundExecution.current?.check();
      return operation();
    }
    if (!_initialized || directory == null) {
      throw StateError('Application mutation lease is unavailable');
    }
    // Every box shares this SQLite writer lock. A per-box isolate queue lets
    // another box synchronously wait for a transaction whose async IO needs
    // this same event loop to commit, freezing Flutter until busy_timeout.
    final databasePath = '${directory.path}/box_mutations.sqlite';
    final previous = _inProcessBoxLocks[databasePath];
    final completion = Completer<void>();
    _inProcessBoxLocks[databasePath] = completion.future;
    if (previous != null) await previous;
    // Begin before SQLite admission so UIKit does not suspend a process
    // holding a POSIX SQLite writer lock during ordinary backgrounding.
    IosStorageExecutionGuard? backgroundTask;
    sqlite.Database? database;
    int? writerLease;
    try {
      final guard = backgroundTask = await IosStorageExecutionGuard.acquire();
      guard.check();
      database = sqlite.sqlite3.open(databasePath);
      // Cross-isolate contention must yield rather than block Flutter's UI
      // isolate for up to five seconds inside SQLite's native busy handler.
      database.execute('PRAGMA busy_timeout = 0');
      final openedDatabase = database;
      Future<void> executeWithRetry(
        String statement, {
        bool admitting = false,
      }) async {
        final wait = Stopwatch()..start();
        while (true) {
          if (admitting) guard.check();
          try {
            openedDatabase.execute(statement);
            return;
          } on sqlite.SqliteException catch (error) {
            if ((error.resultCode != 5 && error.resultCode != 6) ||
                wait.elapsed >= const Duration(seconds: 5)) {
              rethrow;
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
      }

      await executeWithRetry('BEGIN IMMEDIATE', admitting: true);
      writerLease = ++_nextWriterLease;
      _activeWriterLeases[writerLease] = Stopwatch()..start();
      final lease = _MutationLease(directory.path);
      try {
        final result = await runZoned(
          operation,
          zoneValues: {#peerlinkMutationLease: lease},
        );
        // A concurrent connection can briefly retain a shared read lock.
        // Retry COMMIT on this transaction, never repeat file writes/mutations.
        await executeWithRetry('COMMIT');
        return result;
      } catch (_) {
        database.execute('ROLLBACK');
        rethrow;
      } finally {
        lease.active = false;
      }
    } finally {
      if (writerLease != null) _activeWriterLeases.remove(writerLease);
      try {
        database?.close();
      } finally {
        completion.complete();
        await backgroundTask?.release();
        if (identical(_inProcessBoxLocks[databasePath], completion.future)) {
          _inProcessBoxLocks.remove(databasePath);
        }
      }
    }
  }
}

/// StorageService-owned non-secret adapter over canonical encrypted SQLite.
/// Each operation closes its connection; no new global/key-bearing state.
class CanonicalApplicationState {
  static int _activeConnections = 0;
  static int get activeConnectionCount => _activeConnections;

  static const _keys = {
    'peerlink.contacts',
    'peerlink.settings',
    'peerlink.calls',
    'peerlink.group_meta',
    'peerlink.chats',
    'peerlink.storage_maintenance.version',
  };

  /// Foreground imports all active legacy sources in one transaction. The
  /// encrypted marker and copied nodes commit together, before source cleanup.
  /// Headless never imports or deletes a source, including interrupted cleanup.
  Future<void> openCanonical({
    required Directory legacyDirectory,
    required String databasePath,
    required String? encryptionKey,
    required bool foreground,
    bool deferCleanup = false,
  }) async {
    if (_databasePath != null) return;
    await ApplicationPersistence.withMutationLock('application_state', () async {
      if (encryptionKey != null && !await File(databasePath).exists()) {
        throw StateError('Canonical application database is missing');
      }
      final db = sqlite.sqlite3.open(
        databasePath,
        mode: encryptionKey == null
            ? sqlite.OpenMode.readWriteCreate
            : sqlite.OpenMode.readWrite,
      );
      try {
        if (encryptionKey != null) {
          CanonicalDatabase.configure(db, encryptionKey);
        }
        db.execute('PRAGMA busy_timeout = 0');
        final sources = <String, String>{};
        for (final key in _keys) {
          final file = File('${legacyDirectory.path}/$key.json');
          if (await file.exists()) {
            // Background admission must reject stale sources before reading
            // potentially unbounded legacy application JSON into memory.
            if (!foreground) {
              throw StateError(
                'Application state requires foreground migration',
              );
            }
            sources[key] = await file.readAsString();
          }
        }
        final ready =
            db
                .select(
                  "SELECT name FROM sqlite_master WHERE name = 'application_state_versions'",
                )
                .isNotEmpty &&
            db
                .select(
                  "SELECT version FROM application_state_versions WHERE owner = 'mutable_state'",
                )
                .any((row) => row['version'] == 1);
        if (!foreground && (!ready || sources.isNotEmpty)) {
          throw StateError('Application state requires foreground migration');
        }
        if (!ready) {
          await _transaction(db, () {
            db.execute(
              'CREATE TABLE IF NOT EXISTS application_state_versions '
              '(owner TEXT PRIMARY KEY, version INTEGER NOT NULL)',
            );
            db.execute(
              'CREATE TABLE IF NOT EXISTS application_state_nodes '
              '(box TEXT NOT NULL, path TEXT NOT NULL, kind TEXT NOT NULL, '
              'value_json TEXT, PRIMARY KEY(box, path))',
            );
            db.execute(
              'CREATE TABLE IF NOT EXISTS application_state_sources '
              '(box TEXT PRIMARY KEY, digest TEXT NOT NULL)',
            );
            for (final entry in sources.entries) {
              final value = _decodeSource(entry.key, entry.value);
              _replace(db, entry.key, value);
              db.execute(
                'INSERT INTO application_state_sources VALUES (?, ?)',
                [
                  entry.key,
                  sha256.convert(utf8.encode(entry.value)).toString(),
                ],
              );
              if (!sameState(_read(db, entry.key), value)) {
                throw StateError('Application state validation failed');
              }
            }
            db.execute(
              "INSERT INTO application_state_versions VALUES ('mutable_state', 1)",
            );
          });
        }
        // A crash after commit resumes cleanup using canonical authority. Do
        // not reimport stale JSON over writes already made in the database.
        if (foreground && !deferCleanup) {
          for (final key in sources.keys) {
            final manifest = db.select(
              'SELECT digest FROM application_state_sources WHERE box = ?',
              [key],
            );
            if (manifest.length != 1 ||
                manifest.single['digest'] !=
                    sha256.convert(utf8.encode(sources[key]!)).toString() ||
                !sameState(_read(db, key), _decodeSource(key, sources[key]!))) {
              throw StateError('Migrated application state is missing');
            }
            await File('${legacyDirectory.path}/$key.json').delete();
          }
        }
        _databasePath = databasePath;
        _encryptionKey = encryptionKey;
      } finally {
        db.close();
      }
    });
  }

  static Object? _decodeSource(String key, String raw) {
    if (key == 'peerlink.storage_maintenance.version') return raw;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) throw const FormatException();
      return decoded;
    } catch (_) {
      throw StateError('Invalid legacy application state');
    }
  }

  String? _databasePath;
  String? _encryptionKey;

  void close() {
    _databasePath = null;
    _encryptionKey = null;
  }

  Future<T> _withDatabase<T>(
    FutureOr<T> Function(sqlite.Database) operation, {
    bool readOnly = false,
  }) async {
    final path = _databasePath;
    if (path == null) {
      throw StateError('Canonical application state is unavailable');
    }
    final guard = await IosStorageExecutionGuard.acquire();
    _activeConnections++;
    sqlite.Database? db;
    try {
      guard.check();
      db = sqlite.sqlite3.open(
        path,
        mode: readOnly ? sqlite.OpenMode.readOnly : sqlite.OpenMode.readWrite,
      );
      db.execute('PRAGMA busy_timeout = 0');
      final key = _encryptionKey;
      if (key != null) {
        await CanonicalDatabase.configureWithRetry(db, key);
      }
      guard.check();
      if (readOnly) db.execute('PRAGMA query_only = ON');
      return await operation(db);
    } finally {
      try {
        db?.close();
      } finally {
        _activeConnections--;
        await guard.release();
      }
    }
  }

  /// Infrastructure-only consistent WAL read; never acquires a writer lease.
  Future<T> readSnapshot<T>(T Function(sqlite.Database) read) =>
      _withDatabase((db) {
        db.execute('BEGIN');
        try {
          return read(db);
        } finally {
          db.execute('ROLLBACK');
        }
      }, readOnly: true);

  static void _checkKey(String key) {
    if (!_keys.contains(key)) {
      throw ArgumentError('Unsupported application state key');
    }
  }

  Future<String?> readBox(String key) async {
    _checkKey(key);
    return _withDatabase((db) {
      final value = _read(db, key);
      if (value == null) return null;
      return key == 'peerlink.storage_maintenance.version'
          ? value as String
          : jsonEncode(value);
    });
  }

  /// Selects one existing subtree. Caps are checked in SQL before values cross
  /// into Dart; sibling contacts, profiles and message history are never read.
  Future<Object?> readPath(
    String key,
    List<String> path, {
    int maxNodes = 1024,
    int maxBytes = 64 * 1024,
  }) => readSnapshot(
    (db) =>
        readSnapshotPath(db, key, path, maxNodes: maxNodes, maxBytes: maxBytes),
  );

  /// Reuses the same capped decoder within a caller-owned read transaction.
  static Object? readSnapshotPath(
    sqlite.Database db,
    String key,
    List<String> path, {
    int maxNodes = 1024,
    int maxBytes = 64 * 1024,
    Set<String>? listItemFields,
  }) {
    _checkKey(key);
    if (path.isEmpty ||
        path.length > 8 ||
        path.any((part) => part.length > 512) ||
        maxNodes < 1 ||
        maxNodes > 4096 ||
        maxBytes < 1 ||
        maxBytes > 64 * 1024 ||
        (listItemFields != null &&
            (listItemFields.isEmpty ||
                listItemFields.length > 16 ||
                listItemFields.any(
                  (field) => field.isEmpty || field.length > 512,
                )))) {
      throw ArgumentError('Invalid bounded state selection');
    }
    final encoded = jsonEncode(path);
    final prefix = '${encoded.substring(0, encoded.length - 1)},';
    var predicate = 'box = ? AND (path = ? OR (path >= ? AND path < ?))';
    final arguments = <Object?>[
      key,
      encoded,
      prefix,
      '${encoded.substring(0, encoded.length - 1)}-',
    ];
    if (listItemFields != null) {
      // Keep the list and item containers, then only selected direct fields.
      // Omitted metadata never enters the decoder or its unchanged byte cap.
      predicate +=
          ' AND (path = ? OR json_array_length(path) = ? OR '
          '(json_array_length(path) = ? AND json_extract(path, ?) IN '
          '(${List.filled(listItemFields.length, '?').join(',')})))';
      arguments.addAll([
        encoded,
        path.length + 1,
        path.length + 2,
        '\$[${path.length + 1}]',
        ...listItemFields,
      ]);
    }
    final size = db.select(
      'SELECT count(*) n, coalesce(sum(length(CAST(path AS BLOB)) + '
      'length(CAST(kind AS BLOB)) + coalesce(length(CAST(value_json AS BLOB)),0)),0) b '
      'FROM (SELECT path, kind, value_json FROM application_state_nodes WHERE $predicate LIMIT ?)',
      [...arguments, maxNodes + 1],
    ).single;
    if ((size['n'] as int) > maxNodes || (size['b'] as int) > maxBytes) {
      throw StateError('Application state exceeds bounded admission');
    }
    final rows = db.select(
      'SELECT path, kind, value_json FROM application_state_nodes '
      'WHERE $predicate ORDER BY length(path), path LIMIT ?',
      [...arguments, maxNodes],
    );
    final values = <String, dynamic>{};
    for (final row in rows) {
      final absolute = jsonDecode(row['path'] as String) as List;
      final relative = absolute.sublist(path.length);
      if (relative.length > 8) {
        throw StateError('State depth exceeds admission');
      }
      final dynamic value = switch (row['kind']) {
        'map' => <String, dynamic>{},
        'list' => <dynamic>[],
        'value' => jsonDecode(row['value_json'] as String),
        _ => throw StateError('Invalid application state node'),
      };
      values[jsonEncode(relative)] = value;
      if (relative.isEmpty) continue;
      final parent =
          values[jsonEncode(relative.sublist(0, relative.length - 1))];
      final index = relative.last;
      if (parent is List && index is int && index >= 0 && index < maxNodes) {
        while (parent.length <= index) {
          parent.add(null);
        }
        parent[index] = value;
      } else if (parent is Map && index is String) {
        parent[index] = value;
      } else {
        throw StateError('Invalid bounded application state parent');
      }
    }
    return values['[]'];
  }

  Future<void> writeBox(String key, String value) async {
    _checkKey(key);
    final decoded = _decodeSource(key, value);
    await ApplicationPersistence.withMutationLock(
      key,
      () => _withDatabase(
        (db) => _transaction(db, () => _replace(db, key, decoded)),
      ),
    );
  }

  /// Mutates a single top-level entry under the same cross-process lease as
  /// foreground box writes. Never reconstructs unrelated entries.
  Future<void> writeEntry(String key, String entry, Object? value) async {
    _checkKey(key);
    final root = jsonEncode([entry]);
    final prefix = '${root.substring(0, root.length - 1)},';
    await ApplicationPersistence.withMutationLock(
      key,
      () => _withDatabase(
        (db) => _transaction(db, () {
          db.execute(
            'INSERT OR IGNORE INTO application_state_nodes VALUES (?, ?, ?, NULL)',
            [key, '[]', 'map'],
          );
          db.execute(
            'DELETE FROM application_state_nodes WHERE box = ? AND '
            '(path = ? OR substr(path, 1, ?) = ?)',
            [key, root, prefix.length, prefix],
          );
          for (final node in _nodes(value).entries) {
            final path = jsonDecode(node.key) as List;
            db.execute(
              'INSERT INTO application_state_nodes VALUES (?, ?, ?, ?)',
              [
                key,
                jsonEncode([entry, ...path]),
                ...node.value,
              ],
            );
          }
        }),
      ),
    );
  }

  /// Selected map subtrees only, committed together. Caller holds the shared
  /// mutation lease while reading the capped current values.
  Future<void> writePaths(String key, Map<List<String>, Object?> values) async {
    _checkKey(key);
    await ApplicationPersistence.withMutationLock(
      key,
      () => _withDatabase(
        (db) => _transaction(db, () {
          for (final entry in values.entries) {
            final path = entry.key;
            if (path.isEmpty ||
                path.length > 8 ||
                path.any((part) => part.isEmpty || part.length > 512)) {
              throw ArgumentError('Invalid bounded state path');
            }
            for (var depth = 0; depth < path.length; depth++) {
              final parent = jsonEncode(path.sublist(0, depth));
              db.execute(
                'INSERT OR IGNORE INTO application_state_nodes VALUES (?, ?, ?, NULL)',
                [key, parent, 'map'],
              );
              if (db.select(
                    'SELECT kind FROM application_state_nodes WHERE box=? AND path=?',
                    [key, parent],
                  ).single['kind'] !=
                  'map') {
                throw StateError('Invalid bounded state parent');
              }
            }
            final root = jsonEncode(path);
            final prefix = '${root.substring(0, root.length - 1)},';
            db.execute(
              'DELETE FROM application_state_nodes WHERE box=? AND '
              '(path=? OR substr(path,1,?)=?)',
              [key, root, prefix.length, prefix],
            );
            final nodes = _nodes(entry.value);
            if (nodes.length > 1024 ||
                utf8.encode(jsonEncode(entry.value)).length > 64 * 1024) {
              throw StateError('Application state exceeds bounded admission');
            }
            for (final node in nodes.entries) {
              db.execute(
                'INSERT INTO application_state_nodes VALUES (?, ?, ?, ?)',
                [
                  key,
                  jsonEncode([...path, ...jsonDecode(node.key) as List]),
                  ...node.value,
                ],
              );
            }
          }
        }),
      ),
    );
  }

  Future<Map<String, dynamic>> mutateBox(
    String key,
    void Function(Map<String, dynamic>) mutate,
  ) async {
    _checkKey(key);
    return ApplicationPersistence.withMutationLock(
      key,
      () => _withDatabase(
        (db) => _transaction(db, () {
          final box = Map<String, dynamic>.from(
            (_read(db, key) as Map?) ?? <String, dynamic>{},
          );
          mutate(box);
          _replace(db, key, box);
          return box;
        }),
      ),
    );
  }

  Future<void> deleteBox(String key) async {
    _checkKey(key);
    await ApplicationPersistence.withMutationLock(
      key,
      () => _withDatabase(
        (db) => _transaction(
          db,
          () => db.execute(
            'DELETE FROM application_state_nodes WHERE box = ?',
            [key],
          ),
        ),
      ),
    );
  }

  // Containers retain type, empty values, array order and null. Paths are JSON
  // arrays (not separators), preserving arbitrary user/domain record IDs.
  static Map<String, List<String?>> _nodes(Object? value) {
    final result = <String, List<String?>>{};
    void visit(Object? value, List<Object> path) {
      final kind = value is Map
          ? 'map'
          : value is List
          ? 'list'
          : 'value';
      result[jsonEncode(path)] = [
        kind,
        kind == 'value' ? jsonEncode(value) : null,
      ];
      if (value is Map) {
        for (final entry in value.entries) {
          visit(entry.value, [...path, entry.key as String]);
        }
      } else if (value is List) {
        for (var i = 0; i < value.length; i++) {
          visit(value[i], [...path, i]);
        }
      }
    }

    visit(value, []);
    return result;
  }

  /// Compare persisted JSON semantics independently of object property order.
  static bool sameState(Object? left, Object? right) {
    final a = _nodes(left);
    final b = _nodes(right);
    return a.length == b.length &&
        a.entries.every((entry) {
          final value = b[entry.key];
          return value != null &&
              value[0] == entry.value[0] &&
              value[1] == entry.value[1];
        });
  }

  static Object? _read(sqlite.Database db, String key) {
    final rows = db.select(
      'SELECT path, kind, value_json FROM application_state_nodes '
      'WHERE box = ? ORDER BY length(path), path',
      [key],
    );
    if (rows.isEmpty) return null;
    final values = <String, dynamic>{};
    for (final row in rows) {
      final path = jsonDecode(row['path'] as String) as List;
      final dynamic value = switch (row['kind']) {
        'map' => <String, dynamic>{},
        'list' => <dynamic>[],
        'value' => jsonDecode(row['value_json'] as String),
        _ => throw StateError('Invalid application state node'),
      };
      values[row['path'] as String] = value;
      if (path.isEmpty) continue;
      final parent = values[jsonEncode(path.sublist(0, path.length - 1))];
      final index = path.last;
      if (parent is List && index is int) {
        while (parent.length <= index) {
          parent.add(null);
        }
        parent[index] = value;
      } else if (parent is Map && index is String) {
        parent[index] = value;
      } else {
        throw StateError('Invalid application state parent');
      }
    }
    return values['[]'];
  }

  static void _replace(sqlite.Database db, String key, Object? value) {
    final before = {
      for (final row in db.select(
        'SELECT path, kind, value_json FROM application_state_nodes WHERE box = ?',
        [key],
      ))
        row['path'] as String: [row['kind'], row['value_json']],
    };
    final after = _nodes(value);
    for (final path in before.keys.where((path) => !after.containsKey(path))) {
      db.execute(
        'DELETE FROM application_state_nodes WHERE box = ? AND path = ?',
        [key, path],
      );
    }
    for (final entry in after.entries) {
      final old = before[entry.key];
      if (old != null && old[0] == entry.value[0] && old[1] == entry.value[1]) {
        continue;
      }
      db.execute(
        'INSERT INTO application_state_nodes VALUES (?, ?, ?, ?) '
        'ON CONFLICT(box, path) DO UPDATE SET kind=excluded.kind, value_json=excluded.value_json',
        [key, entry.key, ...entry.value],
      );
    }
  }

  static Future<void> _execute(sqlite.Database db, String statement) async {
    final wait = Stopwatch()..start();
    while (true) {
      if (statement == 'BEGIN IMMEDIATE') InboundExecution.current?.check();
      try {
        db.execute(statement);
        return;
      } on sqlite.SqliteException catch (error) {
        if ((error.resultCode != 5 && error.resultCode != 6) ||
            wait.elapsed >= const Duration(seconds: 5)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }

  static Future<T> _transaction<T>(
    sqlite.Database db,
    T Function() operation,
  ) async {
    await _execute(db, 'BEGIN IMMEDIATE');
    try {
      final result = operation();
      await _execute(db, 'COMMIT');
      return result;
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}
