// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/ios_nse_sqlite_probe.dart';
import 'package:peerlink/app/background/ios_nse_probe.dart';

void main() {
  test(
    'relative temporary root is rejected before creating artifacts',
    () async {
      await expectLater(runNseSqliteProbe(Directory('.')), throwsArgumentError);
    },
  );
  test('loader failures use a closed sanitized classification', () {
    expect(
      classifyNseProbeFailure(ArgumentError('No asset with id secret')),
      'asset_mapping',
    );
    expect(
      classifyNseProbeFailure(
        ArgumentError('Failed to load dynamic library /private'),
      ),
      'asset_load',
    );
    expect(classifyNseProbeFailure(ArgumentError('secret')), 'native_asset');
    expect(
      classifyNseProbeFailure(const FileSystemException('secret')),
      'temp_io',
    );
    expect(classifyNseProbeFailure(StateError('secret')), 'sqlite');
  });

  test('bridge unavailable and never replying remain timeout-safe', () async {
    expect(
      await deliverNseProbeResult(
        false,
        'sqlite',
        send: (_, _) async {
          throw StateError('unavailable');
        },
      ),
      isFalse,
    );
    expect(
      await deliverNseProbeResult(
        true,
        'none',
        send: (_, _) => Completer<void>().future,
      ),
      isFalse,
    );
    expect(
      await deliverNseProbeResult(
        true,
        'none',
        send: (passed, failure) async {
          expect(passed, isTrue);
          expect(failure, 'none');
        },
      ),
      isTrue,
    );
  });

  test(
    'bundled SQLite read-back closes and removes only probe artifacts',
    () async {
      final root = await Directory.systemTemp.createTemp('peerlink-nse-test-');
      addTearDown(() => root.delete(recursive: true));
      final existing = File('${root.path}/existing.sqlite');
      await existing.writeAsString('untouched production sentinel');
      await runNseSqliteProbe(root);
      expect(await existing.readAsString(), 'untouched production sentinel');
      expect(await root.list().map((entry) => entry.path).toList(), [
        existing.path,
      ]);
      // A second invocation proves the previous connection/file was released.
      await runNseSqliteProbe(root);
      expect(await root.list().length, 1);
    },
  );

  test(
    'parallel probes use separate files and leave no DB artifacts',
    () async {
      final root = await Directory.systemTemp.createTemp('peerlink-nse-test-');
      addTearDown(() => root.delete(recursive: true));
      await Future.wait(List.generate(3, (_) => runNseSqliteProbe(root)));
      expect(await root.list().isEmpty, isTrue);
    },
  );

  test('unavailable temporary root propagates failure', () async {
    final root = await Directory.systemTemp.createTemp('peerlink-nse-test-');
    await root.delete();
    await expectLater(
      runNseSqliteProbe(root),
      throwsA(isA<FileSystemException>()),
    );
    expect(await root.exists(), isFalse);
  });
}
