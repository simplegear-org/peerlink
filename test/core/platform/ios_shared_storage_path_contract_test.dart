// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/platform/ios_shared_storage_access.dart';

void main() {
  group('Swift/Foundation path contract', () {
    Directory? build;
    late String executable;
    setUpAll(() async {
      final created = await Directory.systemTemp.createTemp(
        'shared-path-contract-',
      );
      build = created;
      executable = '${created.path}/worker';
      final result = await Process.run('xcrun', [
        'swiftc',
        '-module-cache-path',
        '${created.path}/cache',
        'ios/PeerLinkNotificationService/NotificationDeliverySession.swift',
        'ios/PeerLinkNotificationService/SharedStorageFoundation.swift',
        'test/native/ios/shared_storage_path_contract_worker.swift',
        '-o',
        executable,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    });
    tearDownAll(() async => build?.delete(recursive: true));

    for (final base in ['/tmp', Directory.systemTemp.path]) {
      test('real Swift to Dart POSIX contract for $base', () async {
        final container = await Directory(base).createTemp('shared-contract-');
        final canonical = await container.resolveSymbolicLinks();
        // Exercise Foundation aliases explicitly, regardless of TMPDIR spelling.
        final alias = canonical.replaceFirst(RegExp(r'^/private/'), '/');
        final worker = await Process.start(executable, [alias]);
        final replies = StreamIterator(
          worker.stdout.transform(utf8.decoder).transform(const LineSplitter()),
        );
        final errors = worker.stderr.transform(utf8.decoder).join();
        final access = IosSharedStorageAccess(
          invoke: (method, args) async {
            worker.stdin.writeln(jsonEncode({'method': method, ...args}));
            expect(
              await replies.moveNext().timeout(const Duration(seconds: 10)),
              isTrue,
            );
            final reply = jsonDecode(replies.current) as Map;
            if (reply.containsKey('failure')) {
              throw PlatformException(
                code: 'shared_storage_unavailable',
                details: reply['failure'],
              );
            }
            return method == 'release' ? true : reply;
          },
        );
        try {
          // Missing ready-only root fails, releases EX/SH, then acquire can retry.
          await expectLater(
            access.acquire(requireReady: true),
            throwsA(isA<PlatformException>()),
          );
          final handle = await access.acquire(requireReady: false);
          expect(handle.root.path, '$canonical/peerlink');
          expect(await handle.root.resolveSymbolicLinks(), handle.root.path);
          expect(handle.nativeReady, isFalse);
          await handle.release();
          final again = await access.acquire(requireReady: false);
          expect(again.root.path, handle.root.path);
          await again.release();
        } finally {
          await worker.stdin.close();
          expect(await worker.exitCode, 0, reason: await errors);
          await replies.cancel();
          await container.delete(recursive: true);
        }
      });
    }
  }, skip: Platform.isMacOS ? false : 'Requires macOS Foundation and xcrun swiftc');
}
