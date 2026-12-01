// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'sqlcipher_fault_vfs.dart';

void main() {
  for (final missing in [true, false]) {
    test(
      'fault compiler ${missing ? 'spawn' : 'exit'} failure cleans its directory',
      () async {
        final parent = await Directory.systemTemp.createTemp(
          'vfs-compiler-test-',
        );
        try {
          await expectLater(
            SqlcipherFaultVfs.compile(
              compiler: missing
                  ? '${parent.path}/missing-compiler'
                  : '/usr/bin/false',
              temporaryDirectory: parent,
            ),
            throwsA(isA<ProcessException>()),
          );
          expect(await parent.list().toList(), isEmpty);
        } finally {
          await parent.delete(recursive: true);
        }
      },
    );
  }
}
