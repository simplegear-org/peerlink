// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:sqlite3/sqlite3.dart';
import '../../support/isolated_flutter_worker_project.dart';
import '../../support/shared_relocation_secrets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'two SQLCipher processes serialize writes, SIGKILL rolls back and replay deduplicates',
    () async {
      final root = await Directory.systemTemp.createTemp('shared-sql-process-');
      final projects = <Directory>[];
      final children = <Process>[];
      final outputs = <Future<String>>[];
      final exits = <Future<int>>[];
      int? killedPid;
      var sdk = File(Platform.resolvedExecutable).parent;
      while (!File('${sdk.path}/bin/flutter').existsSync() &&
          sdk.parent.path != sdk.path) {
        sdk = sdk.parent;
      }
      final path = '${root.path}/${CanonicalDatabase.relativePath}';
      await File(path).parent.create(recursive: true);
      final db = sqlite3.open(path);
      try {
        CanonicalDatabase.configure(
          db,
          SharedRelocationFixtureSecrets().values[CanonicalDatabase.keyName]!,
        );
        db.execute('PRAGMA journal_mode=WAL');
        db.execute('CREATE TABLE fixture_records (id TEXT PRIMARY KEY)');
        db.execute('CREATE TABLE fixture_counter (n INTEGER NOT NULL)');
        db.execute('INSERT INTO fixture_counter VALUES (0)');
        for (var i = 0; i < 2; i++) {
          projects.add(await createIsolatedFlutterWorkerProject());
        }
        Future<int> start(String role, int project) async {
          final child = await Process.start(
            '${sdk.path}/bin/flutter',
            [
              'test',
              '--no-pub',
              '--no-test-assets',
              '--concurrency',
              '1',
              '--reporter',
              'expanded',
              File(
                'tool/shared_sqlcipher_process_worker_test.dart',
              ).absolute.path,
            ],
            workingDirectory: projects[project].path,
            environment: {
              'SHARED_SQL_ROOT': root.path,
              'SHARED_SQL_ROLE': role,
            },
          );
          children.add(child);
          outputs.add(
            Future.wait([
              child.stdout.transform(utf8.decoder).join(),
              child.stderr.transform(utf8.decoder).join(),
            ]).then((values) => values.join('\n')),
          );
          exits.add(child.exitCode);
          return children.length - 1;
        }

        Future<void> waitFor(String name) async {
          final until = DateTime.now().add(const Duration(seconds: 60));
          while (!File('${root.path}/$name').existsSync()) {
            if (DateTime.now().isAfter(until)) {
              fail('Synthetic worker did not reach $name');
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }

        final runner = await start('runner', 0), nse = await start('nse', 1);
        await Future.wait([waitFor('runner-ready'), waitFor('nse-ready')]);
        expect(
          await File('${root.path}/runner-ready').readAsString(),
          isNot(await File('${root.path}/nse-ready').readAsString()),
        );
        await File('${root.path}/go').writeAsString('go', flush: true);
        for (final index in [runner, nse]) {
          expect(await exits[index], 0, reason: await outputs[index]);
        }
        final kill = await start('kill', 0);
        await waitFor('uncommitted');
        killedPid = int.parse(
          await File('${root.path}/uncommitted').readAsString(),
        );
        // Independent connection can still read only committed rows in WAL mode.
        expect(db.select('SELECT n FROM fixture_counter').single['n'], 100);
        expect(
          db.select('SELECT count(*) n FROM fixture_records').single['n'],
          100,
        );
        expect(Process.killPid(killedPid, ProcessSignal.sigkill), true);
        expect(await exits[kill], isNot(0));
        killedPid = null;
        final replay = await start('runner', 1);
        expect(await exits[replay], 0, reason: await outputs[replay]);
        expect(db.select('SELECT n FROM fixture_counter').single['n'], 100);
        expect(
          db.select('SELECT count(*) n FROM fixture_records').single['n'],
          100,
        );
        expect(db.select('PRAGMA integrity_check').single.values.first, 'ok');
        expect(db.select('PRAGMA foreign_key_check'), isEmpty);
        db.select('PRAGMA wal_checkpoint(TRUNCATE)');
        // Actual contiguous-byte check, not a substring search on decoded ciphertext.
        expect(
          latin1.decode(await File(path).readAsBytes()).contains('runner-0'),
          false,
        );
        final wrong = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          expect(
            () => CanonicalDatabase.configure(wrong, 'b' * 64),
            throwsStateError,
          );
        } finally {
          wrong.close();
        }
      } finally {
        if (killedPid != null) {
          Process.killPid(killedPid, ProcessSignal.sigkill);
        }
        for (final child in children) {
          child.kill();
        }
        db.close();
        for (final project in projects) {
          await project.delete(recursive: true);
        }
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
