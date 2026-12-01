// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_migration_progress.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../fixtures/storage_3143/file_fixture_secrets.dart';
import '../../fixtures/storage_3143/legacy_fixture.dart';
import '../../support/isolated_flutter_worker_project.dart';

String _flutterExecutable() {
  final config = File('.dart_tool/package_config.json');
  final packages =
      (jsonDecode(config.readAsStringSync()) as Map)['packages'] as List;
  final flutter = packages.cast<Map>().singleWhere(
    (p) => p['name'] == 'flutter',
  );
  final packageRoot = config.absolute.uri.resolve(flutter['rootUri'] as String);
  return '${Directory.fromUri(packageRoot).parent.parent.path}/bin/flutter';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workerProject;
  setUpAll(
    () async => workerProject = await createIsolatedFlutterWorkerProject(),
  );
  tearDownAll(() async => workerProject.delete(recursive: true));
  for (final phase in [
    'database_export',
    'database_prepared',
    'inventory',
    'staging',
    'before_media_write',
    'after_media_write',
    'before_media_commit',
    'after_media_commit',
    'media_encrypted',
    'references_migrated',
    'before_media_source_unlink',
    'after_media_source_unlink',
    'validation',
    'canonical_promoted',
    'media_source_deleted',
    'legacy_cleanup',
    'source_deleted',
    'recovery_snapshot_deleted',
    'before_complete',
    'complete',
    'group_keys_before_commit',
    'group_keys_imported',
    'group_keys_cleaned',
    'group_keys_complete',
    'group_key_rotation',
    'shared:before_media_write',
    'shared:canonical_promoted',
    'shared:source_deleted',
    'shared:before_complete',
  ]) {
    final shared = phase.startsWith('shared:');
    final workerPhase = shared ? phase.substring(7) : phase;
    test(
      'real host SIGKILL at $phase resumes the frozen 3.14.3 fixture',
      () async {
        final sandbox = await Directory.systemTemp.createTemp(
          'peerlink-process-migration-',
        );
        final root = Directory('${sandbox.path}/peerlink');
        final legacyRoot = shared ? Directory('${sandbox.path}/legacy') : root;
        final fixture = Legacy3143Fixture(legacyRoot);
        Process? worker;
        Future<String>? output;
        Future<String>? errors;
        int? workerPid;
        StorageService? storage;
        try {
          // A larger source gives the parent a bounded window to observe stage IO.
          await fixture.create(
            textMessages: phase == 'database_export' ? 30000 : 12,
          );
          worker = await Process.start(_flutterExecutable(), [
            'test',
            '--no-pub',
            '--no-test-assets',
            '--reporter',
            'expanded',
            '--dart-define=MIGRATION_FIXTURE_ROOT=${legacyRoot.path}',
            if (shared)
              '--dart-define=MIGRATION_FIXTURE_SHARED_ROOT=${root.path}',
            '--dart-define=MIGRATION_FIXTURE_CHECKPOINT=$workerPhase',
            File(
              'test/fixtures/storage_3143/migration_process_worker.dart',
            ).absolute.path,
          ], workingDirectory: workerProject.path);
          output = worker.stdout.transform(utf8.decoder).join();
          errors = worker.stderr.transform(utf8.decoder).join();
          int? earlyExit;
          final exitFuture = worker.exitCode.then((code) {
            earlyExit = code;
            return code;
          });
          final marker = File('${sandbox.path}/worker-checkpoint');
          final deadline = Stopwatch()..start();
          var reached = false;
          while (deadline.elapsed < const Duration(seconds: 45)) {
            if (earlyExit != null) {
              fail(
                'Worker exited before checkpoint: ${await output}\n${await errors}',
              );
            }
            if (await marker.exists()) {
              final value = await marker.readAsString();
              workerPid = int.tryParse(value);
              reached =
                  workerPid != null &&
                  (phase != 'database_export' ||
                      await File(
                        '${root.path}/${CanonicalDatabase.relativePath}.stage',
                      ).exists());
              if (reached) break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(
            reached,
            isTrue,
            reason: 'Worker did not reach requested checkpoint',
          );
          expect(Process.killPid(workerPid!, ProcessSignal.sigkill), isTrue);
          final exit = await exitFuture.timeout(const Duration(seconds: 20));
          expect(
            exit,
            isNot(0),
            reason: 'SIGKILL must not appear as graceful success',
          );
          await output;
          await errors;
          worker = null;
          workerPid = null;
          final secrets = FileFixtureSecrets(
            File('${sandbox.path}/fixture-secrets.json'),
          );
          double? confirmedBeforeKill;
          final key = await secrets.read(CanonicalDatabase.keyName);
          if (key != null &&
              await File(
                '${root.path}/${CanonicalDatabase.relativePath}',
              ).exists()) {
            final observed = sqlite3.open(
              '${root.path}/${CanonicalDatabase.relativePath}',
            );
            try {
              CanonicalDatabase.configure(observed, key);
              if (observed
                  .select(
                    "SELECT 1 FROM sqlite_master WHERE name='canonical_storage_progress'",
                  )
                  .isNotEmpty) {
                confirmedBeforeKill =
                    (observed
                                .select(
                                  'SELECT fraction FROM canonical_storage_progress WHERE id=1',
                                )
                                .firstOrNull?['fraction']
                            as num?)
                        ?.toDouble();
              }
            } finally {
              observed.close();
            }
          }
          final observations = <StorageMigrationProgress>[];
          storage = StorageService(
            secretStore: secrets,
            rootDirectoryResolver: () async => root,
            legacySourceRoot: shared ? legacyRoot : null,
            legacyHistoricalRoots: shared ? [legacyRoot] : null,
            onMigrationProgress: observations.add,
          );
          await storage.init();
          var minimum = confirmedBeforeKill ?? 0;
          for (final observation in observations) {
            final value = observation.overallFraction;
            if (value == null) continue;
            expect(value, greaterThanOrEqualTo(minimum));
            if (observation.stage != StorageMigrationStage.complete) {
              expect(value, lessThan(1));
            }
            minimum = value;
          }
          expect(storage.getSettings().get('theme'), 'dark');
          final db = sqlite3.open(
            '${root.path}/${CanonicalDatabase.relativePath}',
          );
          try {
            CanonicalDatabase.configure(
              db,
              (await secrets.read(CanonicalDatabase.keyName))!,
            );
            expect(
              db.select(
                'SELECT count(*) n FROM group_key_history WHERE group_id=? AND key_version=1',
                ['group:fixture'],
              ).single['n'],
              1,
            );
            if (phase == 'group_key_rotation') {
              expect(
                db.select(
                  'SELECT key_version FROM group_key_current WHERE group_id=?',
                  ['group:fixture'],
                ).single['key_version'],
                1,
              );
              expect(
                db.select(
                  'SELECT count(*) n FROM group_key_history WHERE group_id=? AND key_version=2',
                  ['group:fixture'],
                ).single['n'],
                0,
              );
            }
            expect(
              db
                  .select(
                    'SELECT phase FROM canonical_storage_migration WHERE version=2',
                  )
                  .single['phase'],
              'complete',
            );
            expect(
              db.select('SELECT count(*) n FROM chat_messages').single['n'],
              2 * ((phase == 'database_export' ? 30000 : 12) + 4),
            );
            expect(
              db
                  .select(
                    'SELECT count(*) n FROM media_legacy_sources WHERE cleaned=0',
                  )
                  .single['n'],
              0,
            );
            final path =
                (jsonDecode(
                          db
                                  .select(
                                    "SELECT payload_json FROM chat_messages WHERE message_id='sample-0.mp4' LIMIT 1",
                                  )
                                  .single['payload_json']
                              as String,
                        )
                        as Map)['localFilePath']
                    as String;
            expect(
              await File((await storage.openMedia(path))!).readAsBytes(),
              fixture.mediaBytes['media/peer/sample-0.mp4'],
            );
            expect(
              db
                  .select(
                    'SELECT count(*) n FROM canonical_storage_sources WHERE cleaned=0',
                  )
                  .single['n'],
              0,
            );
          } finally {
            db.close();
          }
          expect(
            fixture.file('sqlite/peerlink_chat.sqlite').existsSync(),
            isFalse,
          );
          for (final source in fixture.mediaBytes.keys) {
            expect(fixture.file(source).existsSync(), isFalse);
          }
          await storage.dispose();
          storage = StorageService(
            secretStore: secrets,
            rootDirectoryResolver: () async => root,
          );
          await storage.initLightweight();
          expect(storage.getSettings().get('theme'), 'dark');
        } finally {
          if (workerPid != null) {
            Process.killPid(workerPid, ProcessSignal.sigkill);
          }
          if (worker != null) {
            worker.kill();
            await worker.exitCode;
          }
          await storage?.dispose();
          await sandbox.delete(recursive: true);
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
      skip: Platform.isWindows
          ? 'Host SIGKILL requires a POSIX test host'
          : false,
    );
  }
}
