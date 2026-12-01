// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:sqlite3/sqlite3.dart';
import '../../fixtures/storage_3143/legacy_fixture.dart';
import '../../support/shared_relocation_secrets.dart';
import '../../support/isolated_flutter_worker_project.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workerProject;
  setUpAll(
    () async => workerProject = await createIsolatedFlutterWorkerProject(),
  );
  tearDownAll(() async => workerProject.delete(recursive: true));
  var sdk = File(Platform.resolvedExecutable).parent;
  while (!File('${sdk.path}/bin/flutter').existsSync() &&
      sdk.parent.path != sdk.path) {
    sdk = sdk.parent;
  }
  final flutter = '${sdk.path}/bin/flutter';

  for (final phase in [
    'database_copy_chunk',
    'database_copied',
    'media_copy_chunk',
    'destination_verified',
    'promoted',
    'source_file_removed',
    'complete',
  ]) {
    test(
      'real SIGKILL relocation at $phase preserves SQLCipher/PLM1/history',
      () async {
        final sandbox = Directory(
          (await Directory.systemTemp.createTemp(
            'shared-kill-',
          )).resolveSymbolicLinksSync(),
        );
        final source = await Directory('${sandbox.path}/source').create();
        await Directory('${sandbox.path}/target').create();
        final secrets = SharedRelocationFixtureSecrets();
        final storage = StorageService(
          secretStore: secrets,
          rootDirectoryResolver: () async => source,
        );
        Process? child;
        int? killedPid;
        try {
          await Legacy3143Fixture(source).create();
          await storage.init();
          await storage.getSettings().put(
            'peerlink.notification_text_preview.v1',
            true,
          );
          final key = secrets.values[CanonicalDatabase.keyName]!;
          final history = CanonicalGroupKeyStore(
            '${source.path}/${CanonicalDatabase.relativePath}',
            key,
          );
          for (final version in [1, 2]) {
            await history.write({
              '${CanonicalGroupKeyStore.keyPrefix}g': base64Encode(
                List.filled(32, version),
              ),
              '${CanonicalGroupKeyStore.versionPrefix}g': version,
            }, null);
          }
          await storage.dispose();
          final before = sqlite3.open(
            '${source.path}/${CanonicalDatabase.relativePath}',
          );
          CanonicalDatabase.configure(before, key);
          final count = before
              .select('SELECT count(*) n FROM chat_messages')
              .single['n'];
          before.close();
          List<String> args() => [
            'test',
            '--no-pub',
            '--no-test-assets',
            '--concurrency',
            '1',
            '--reporter',
            'expanded',
            File(
              'tool/shared_relocation_process_worker_test.dart',
            ).absolute.path,
          ];
          child = await Process.start(
            flutter,
            args(),
            workingDirectory: workerProject.path,
            environment: {
              'SHARED_RELOCATION_ROOT': sandbox.path,
              'SHARED_RELOCATION_KILL': phase,
            },
          );
          final output = child.stdout.transform(utf8.decoder).join();
          final errors = child.stderr.transform(utf8.decoder).join();
          int? earlyExit;
          final exit = child.exitCode.then((value) {
            earlyExit = value;
            return value;
          });
          final marker = File('${sandbox.path}/checkpoint');
          final watch = Stopwatch()..start();
          while (!await marker.exists() &&
              earlyExit == null &&
              watch.elapsed < const Duration(seconds: 45)) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(
            await marker.exists(),
            true,
            reason: 'Worker never reached $phase; early exit=$earlyExit',
          );
          final checkpoint = (await marker.readAsString()).split('|');
          expect(checkpoint.last, phase);
          killedPid = int.parse(checkpoint.first);
          expect(Process.killPid(killedPid, ProcessSignal.sigkill), true);
          expect(await exit, isNot(0), reason: await output + await errors);
          killedPid = null;
          for (var replay = 0; replay < 2; replay++) {
            final result = await Process.run(
              flutter,
              args(),
              workingDirectory: workerProject.path,
              environment: {
                'SHARED_RELOCATION_ROOT': sandbox.path,
                'SHARED_RELOCATION_KILL': '',
              },
            );
            expect(
              result.exitCode,
              0,
              reason: '${result.stdout}\n${result.stderr}',
            );
          }
          final targetPath =
              '${sandbox.path}/target/${CanonicalDatabase.relativePath}';
          final after = sqlite3.open(targetPath);
          CanonicalDatabase.configure(after, key);
          expect(
            after.select('SELECT count(*) n FROM chat_messages').single['n'],
            count,
          );
          expect(
            after.select('PRAGMA integrity_check').single.values.first,
            'ok',
          );
          after.close();
          final copied = CanonicalGroupKeyStore(targetPath, key);
          expect(
            await copied.readVersion('g', 1),
            base64Encode(List.filled(32, 1)),
          );
          expect(
            await copied.readVersion('g', 2),
            base64Encode(List.filled(32, 2)),
          );
        } finally {
          if (killedPid != null) {
            Process.killPid(killedPid, ProcessSignal.sigkill);
          }
          child?.kill();
          await storage.dispose();
          ApplicationPersistence.resetForTesting();
          await sandbox.delete(recursive: true);
        }
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
