// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Uses sqlite3 3.x's existing native asset, never a second/system provider.
/// The caller supplies an extension-local temporary root, not a chat DB path.
Future<void> runNseSqliteProbe(Directory temporaryRoot) async {
  if (!temporaryRoot.isAbsolute) {
    throw ArgumentError('NSE probe requires an absolute temporary root');
  }
  final directory = await temporaryRoot.createTemp('peerlink-nse-probe-');
  final path = '${directory.path}/probe.sqlite';
  Database? database;
  try {
    database = sqlite3.open(path);
    database.execute('PRAGMA busy_timeout = 1000');
    database.execute('PRAGMA journal_mode = WAL');
    database.execute('CREATE TABLE probe (id INTEGER PRIMARY KEY, value TEXT)');
    database.execute('INSERT INTO probe VALUES (?, ?)', [1, 'nse-probe']);
    final rows = database.select('SELECT value FROM probe WHERE id = ?', [1]);
    if (rows.length != 1 || rows.single['value'] != 'nse-probe') {
      throw StateError('NSE SQLite read-back failed');
    }
  } finally {
    // Delete only artifacts of the DB created by this invocation. Cleanup
    // failures propagate as FAIL, without exposing paths or exception text.
    database?.close();
    for (final suffix in ['', '-journal', '-wal', '-shm']) {
      final file = File('$path$suffix');
      if (await file.exists()) await file.delete();
    }
    await directory.delete();
  }
}
