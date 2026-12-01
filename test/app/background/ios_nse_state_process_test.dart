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
  for (final control in ['key', 'receipt']) {
    for (final phase in [
      'beforeControl',
      'afterControl',
      'beforeAck',
      'ackAdmission',
    ]) {
      test(
        '$control control SIGKILL/$phase and two independent receiver replays',
        () async {
          final root = await Directory.systemTemp.createTemp(
            'nse-state-process-',
          );
          Future<ProcessResult> worker(String action, {String kill = ''}) =>
              Process.run(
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
                    'test/core/messaging/bounded_inbound_canonical_test.dart',
                  ).absolute.path,
                  '--plain-name',
                  'control process worker',
                ],
                environment: {
                  'NSE_STATE_ROOT': root.path,
                  'NSE_STATE_ACTION': action,
                  'NSE_STATE_KILL': kill,
                  'NSE_STATE_CONTROL': control,
                },
                workingDirectory: workerProject.path,
              );
          try {
            final prepared = await worker('prepare');
            expect(
              prepared.exitCode,
              0,
              reason: '${prepared.stdout}\n${prepared.stderr}',
            );
            final killed = await worker('receive', kill: phase);
            expect(killed.exitCode, isNot(0));
            expect(await File('${root.path}/killed-at').readAsString(), phase);
            for (var i = 0; i < 2; i++) {
              final replay = await worker('receive');
              expect(
                replay.exitCode,
                0,
                reason: '${replay.stdout}\n${replay.stderr}',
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
}
