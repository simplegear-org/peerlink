// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import 'dart:isolate';
import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/features/chat/infrastructure/chat_snapshot_recovery.dart';

/// Runs before any app store/logger is opened. Keeps both source and backup.
class IosStorageRootMigration {
  const IosStorageRootMigration._();
  static const marker = '.ios-durable-root-v2';
  static const historyMarker = '.ios-post-rollback-history-v1';

  static Future<Directory> resolve({
    required Directory destination,
    required List<Directory> legacyRoots,
  }) => Isolate.run(() => _resolveSync(destination, legacyRoots));

  static Directory _resolveSync(Directory destination, List<Directory> roots) {
    final rootMarker = File('${destination.path}/$marker');
    if (rootMarker.existsSync()) {
      _recoverPostRollbackHistory(
        destination,
        roots,
        rootMarker.lastModifiedSync(),
      );
      return destination;
    }
    final stage = Directory('${destination.path}.migration-v2');
    final backup = Directory('${destination.path}.pre-migration-v2');
    if (File('${stage.path}/$marker').existsSync()) {
      return _commit(destination, stage, backup);
    }
    // Only this migration's incomplete staging area can be discarded.
    if (stage.existsSync()) stage.deleteSync(recursive: true);

    Directory source = destination;
    final hasFirstMarker = File(
      '${destination.path}/.ios-durable-root-v1',
    ).existsSync();
    // Capture freshness before opening SQLite can create empty WAL sidecars.
    DateTime latest = _modified(destination);
    final destinationCount = _historyCount(destination);
    var sourceCount = destinationCount;
    for (final candidate in roots) {
      if (candidate.path == destination.path || !candidate.existsSync()) {
        continue;
      }
      final modified = _modified(candidate);
      final candidateCount = _historyCount(candidate);
      final repairWrongRoot = hasFirstMarker && candidateCount > sourceCount;
      final preserveHistory = sourceCount > 0 && candidateCount == 0;
      final newerUnmarkedRoot =
          !hasFirstMarker && !preserveHistory && modified.isAfter(latest);
      final restoreEmptyRoot =
          destinationCount == 0 &&
          candidateCount > 0 &&
          source.path == destination.path;
      if (repairWrongRoot || newerUnmarkedRoot || restoreEmptyRoot) {
        source = candidate;
        sourceCount = candidateCount;
        latest = modified;
      }
    }
    if (source.path == destination.path) {
      destination.createSync(recursive: true);
      File('${destination.path}/$marker').writeAsStringSync('1', flush: true);
      return destination;
    }
    if (backup.existsSync()) {
      throw StateError('iOS storage migration backup already exists');
    }
    stage.createSync(recursive: true);
    _copyDirectory(source, stage);
    if (hasFirstMarker && destinationCount > 0) {
      mergeChatRecoverySnapshot(
        destination: '${stage.path}/sqlite/peerlink_chat.sqlite',
        additional: '${destination.path}/sqlite/peerlink_chat.sqlite',
      );
      final additionalMedia = Directory('${destination.path}/media');
      if (additionalMedia.existsSync()) {
        _copyDirectory(
          additionalMedia,
          Directory('${stage.path}/media')..createSync(recursive: true),
          onlyMissing: true,
        );
      }
    }
    File('${stage.path}/$marker').writeAsStringSync('1', flush: true);
    return _commit(destination, stage, backup);
  }

  static void _recoverPostRollbackHistory(
    Directory destination,
    List<Directory> roots,
    DateTime migratedAt,
  ) {
    final target = File('${destination.path}/sqlite/peerlink_chat.sqlite');
    if (!target.existsSync()) return;
    final database = sqlite3.open(target.path, mode: OpenMode.readOnly);
    try {
      final tables = database.select(
        "SELECT name FROM sqlite_master WHERE name IN ('chat_messages', 'chat_summaries')",
      );
      if (tables.length != 2) return;
    } finally {
      database.close();
    }
    final completed = File('${destination.path}/$historyMarker');
    final checked = completed.existsSync()
        ? Map<String, dynamic>.from(
            jsonDecode(completed.readAsStringSync()) as Map,
          )
        : <String, dynamic>{};
    var changed = false;
    for (var index = 0; index < roots.length; index++) {
      final source = roots[index];
      final sourceDb = File('${source.path}/sqlite/peerlink_chat.sqlite');
      if (source.path == destination.path ||
          !sourceDb.existsSync() ||
          !_modified(source).isAfter(migratedAt)) {
        continue;
      }
      final fingerprint = <String>[];
      for (final suffix in ['', '-wal']) {
        final file = File('${sourceDb.path}$suffix');
        fingerprint.add(
          file.existsSync()
              ? '${file.lengthSync()}:${file.lastModifiedSync().microsecondsSinceEpoch}'
              : 'absent',
        );
      }
      final value = fingerprint.join('|');
      if (checked['$index'] == value) continue;
      mergeChatRecoverySnapshot(
        destination: target.path,
        additional: sourceDb.path,
        onlyNewerMessagesInExistingChats: true,
      );
      checked['$index'] = value;
      changed = true;
    }
    if (changed) {
      final temporary = File('${completed.path}.tmp');
      temporary.writeAsStringSync(jsonEncode(checked), flush: true);
      temporary.renameSync(completed.path);
    }
  }

  static Directory _commit(
    Directory destination,
    Directory stage,
    Directory backup,
  ) {
    if (destination.existsSync()) {
      if (backup.existsSync()) {
        throw StateError('iOS storage migration destination conflict');
      }
      destination.renameSync(backup.path);
    }
    stage.renameSync(destination.path);
    return destination;
  }

  static int _historyCount(Directory root) {
    final file = File('${root.path}/sqlite/peerlink_chat.sqlite');
    if (!file.existsSync()) return 0;
    final database = sqlite3.open(file.path, mode: OpenMode.readOnly);
    try {
      final tables = database.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('chat_messages', 'chat_summaries')",
      );
      var count = 0;
      for (final table in tables) {
        final name = table['name'] as String;
        count +=
            database
                    .select('SELECT COUNT(*) AS count FROM $name')
                    .single['count']
                as int;
      }
      return count;
    } finally {
      database.close();
    }
  }

  static DateTime _modified(Directory root) {
    var latest = DateTime.fromMillisecondsSinceEpoch(0);
    // SQLite/WAL represent the active persisted history; log timestamps do not.
    for (final suffix in [
      'sqlite/peerlink_chat.sqlite',
      'sqlite/peerlink_chat.sqlite-wal',
    ]) {
      final file = File('${root.path}/$suffix');
      if (file.existsSync() && file.lengthSync() > 0) {
        final modified = file.lastModifiedSync();
        if (modified.isAfter(latest)) latest = modified;
      }
    }
    return latest;
  }

  static void _copyDirectory(
    Directory source,
    Directory destination, {
    bool onlyMissing = false,
  }) {
    for (final entry in source.listSync(followLinks: false)) {
      if (entry is Link) throw FileSystemException('Symlink in legacy storage');
      final name = entry.uri.pathSegments.where((part) => part.isNotEmpty).last;
      final path = '${destination.path}/$name';
      if (onlyMissing && entry is File && File(path).existsSync()) {
        continue;
      }
      if (entry is Directory) {
        final directory = Directory(path)..createSync(recursive: true);
        _copyDirectory(entry, directory, onlyMissing: onlyMissing);
      } else if (entry is File) {
        if (name.endsWith('-wal') ||
            name.endsWith('-shm') ||
            name.endsWith('.lock')) {
          continue;
        }
        if (name.endsWith('.sqlite')) {
          final database = sqlite3.open(entry.path, mode: OpenMode.readOnly);
          try {
            database.execute('PRAGMA busy_timeout = 5000');
            // Consistent SQLite snapshot includes committed WAL transactions.
            database.execute('VACUUM INTO ?', [path]);
          } finally {
            database.close();
          }
        } else {
          final copied = entry.copySync(path);
          final handle = copied.openSync(mode: FileMode.append);
          try {
            handle.flushSync();
          } finally {
            handle.closeSync();
          }
        }
      }
    }
  }
}
