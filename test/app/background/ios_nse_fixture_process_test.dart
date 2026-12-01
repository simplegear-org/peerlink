// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import '../../support/isolated_flutter_worker_project.dart';

void main() {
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
  // Each invocation starts a fresh flutter_tester OS process. No receiver
  // identity/session/key survives in the parent or the previous worker.
  for (final scenario in [
    ('w2', 'afterCommit'),
    ('w2', 'ledgerBeforeAck'),
    ('w5', 'partialCiphertext'),
    ('w5', 'ciphertextStaged'),
    ('w5', 'mediaDecrypted'),
    ('w5', 'mediaStored'),
  ]) {
    test(
      'independent process kill/replay ${scenario.$1}/${scenario.$2}',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'nse-process-fixture-',
        );
        Future<ProcessResult> worker(
          String action, {
          String? kill,
          bool noDownload = false,
        }) => Process.run(
          flutter,
          [
            'test',
            '--no-pub',
            '--no-test-assets',
            '--concurrency',
            '1',
            '--reporter',
            'expanded',
            File('tool/ios_nse_fixture_harness_test.dart').absolute.path,
          ],
          environment: {
            'NSE_FIXTURE_ACTION': action,
            'NSE_FIXTURE_ROOT': root.path,
            'NSE_FIXTURE_WORKLOAD': scenario.$1,
            'NSE_FIXTURE_KILL': kill ?? '',
            'NSE_EXPECT_COMPLETED_MEDIA': '${scenario.$2 == 'mediaStored'}',
            'NSE_EXPECT_NO_LEDGER': '${scenario.$2 == 'afterCommit'}',
            'NSE_EXPECT_NO_DOWNLOAD': '$noDownload',
          },
          workingDirectory: workerProject.path,
        );
        try {
          final prepare = await worker('prepare');
          expect(
            prepare.exitCode,
            0,
            reason: '${prepare.stdout}\n${prepare.stderr}',
          );
          final interrupted = await worker('receive', kill: scenario.$2);
          expect(interrupted.exitCode, isNot(0));
          expect(
            await File('${root.path}/killed-at').readAsString(),
            scenario.$2,
          );
          final inspection = await worker('inspect');
          expect(
            inspection.exitCode,
            0,
            reason: '${inspection.stdout}\n${inspection.stderr}',
          );
          for (var replay = 0; replay < 2; replay++) {
            final result = await worker(
              'receive',
              noDownload: replay > 0 || scenario.$2 == 'mediaStored',
            );
            expect(
              result.exitCode,
              0,
              reason: '${result.stdout}\n${result.stderr}',
            );
          }
        } finally {
          await root.delete(recursive: true);
        }
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}
