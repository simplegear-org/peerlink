// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/platform/ios_nse_media_temporary.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink_storage_protection/peerlink_storage_protection.dart';

void main() {
  test('native temporary guards expose only correlated typed stages', () async {
    final sandbox = await Directory.systemTemp.createTemp('nse-temp-private-');
    final parent = await sandbox.resolveSymbolicLinks();
    const name = 'peerlink-nse-12345678-1234-1234-1234-123456789abc';
    final directory = await Directory('$parent/$name').create();
    final lines = <String>[];
    final context = DiagnosticLogger(
      console: (_) {},
      file: lines.add,
      enabled: (_) => true,
    ).context();
    Future<void> check(
      List<String> args,
      String checkpoint,
      String reason,
    ) async {
      lines.clear();
      await expectLater(
        context.run(() => existingNseMediaTemporary(args)),
        throwsStateError,
      );
      final records = lines.map((line) => jsonDecode(line) as Map).toList();
      expect(records.last['checkpoint'], checkpoint);
      expect(records.last['result'], 'failed');
      expect(records.last['reason_code'], reason);
      expect(
        records.every((r) => r['operation_id'] == context.operationId),
        true,
      );
      expect(lines.join(), isNot(contains(parent)));
      expect(lines.join(), isNot(contains(name)));
    }

    try {
      await check([], 'nse_temporary_path_shape', 'invalid_configuration');
      await check([name], 'nse_temporary_path_shape', 'invalid_canonical_root');
      await check(
        ['${directory.path}/'],
        'nse_temporary_path_shape',
        'invalid_canonical_root',
      );
      await check(
        ['$parent/missing/$name'],
        'nse_temporary_entry_type',
        'invalid_canonical_root',
      );
      final alias = await Link('$parent/alias').create(parent);
      await check(
        ['${alias.path}/$name'],
        'nse_temporary_canonical_path',
        'invalid_canonical_root',
      );
      lines.clear();
      await context.run(() => existingNseMediaTemporary([directory.path]));
      final records = lines.map((line) => jsonDecode(line) as Map).toList();
      expect(records.map((r) => r['result']), [
        'start',
        'success',
        'start',
        'success',
        'start',
        'success',
      ]);
      expect(lines.join(), isNot(contains(parent)));
      expect(await directory.list().isEmpty, true);
    } finally {
      await sandbox.delete(recursive: true);
    }
  });
  // Deliberately no TestWidgetsFlutterBinding: the production NSE root uses
  // PlatformDispatcher directly and never creates a Runner services graph.
  test(
    'default protection MethodChannel fails before dispatch without binding',
    () async {
      await expectLater(
        const PeerlinkStorageProtection().prepare(
          path: '/synthetic',
          create: true,
          requireExisting: true,
          temporary: true,
        ),
        throwsA(
          isA<FlutterError>().having(
            (error) => error.toString(),
            'binding prerequisite',
            contains('Binding has not yet been initialized'),
          ),
        ),
      );
    },
  );

  test(
    'existing native temp capability works without binding and rejects aliases',
    () async {
      final sandbox = await Directory.systemTemp.createTemp('nse-temp-test-');
      final parent = await sandbox.resolveSymbolicLinks();
      const name = 'peerlink-nse-12345678-1234-1234-1234-123456789abc';
      final directory = await Directory('$parent/$name').create();
      try {
        final entries = await sandbox.list().length;
        expect(
          (await existingNseMediaTemporary([directory.path])).path,
          directory.path,
        );
        for (final args in <List<String>>[
          [],
          [directory.path, directory.path],
          [name],
          [parent],
          ['$parent/missing/$name'],
          ['$parent/./$name'],
        ]) {
          await expectLater(existingNseMediaTemporary(args), throwsStateError);
        }
        expect(await sandbox.list().length, entries);
        final linkParent = await Directory('$parent/alias').create();
        final link = await Link(
          '${linkParent.path}/$name',
        ).create(directory.path);
        await expectLater(
          existingNseMediaTemporary([link.path]),
          throwsStateError,
        );
        expect(await directory.list().isEmpty, isTrue);
      } finally {
        await sandbox.delete(recursive: true);
      }
    },
  );
}
