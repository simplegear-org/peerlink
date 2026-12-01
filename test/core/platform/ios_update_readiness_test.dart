// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/platform/ios_update_readiness.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  late Directory root;
  late List<String> logs;
  late DiagnosticContext context;
  setUp(() {
    root = Directory(
      Directory.systemTemp
          .createTempSync('update-readiness-')
          .resolveSymbolicLinksSync(),
    );
    logs = [];
    context = DiagnosticLogger(
      console: logs.add,
      file: logs.add,
      enabled: (_) => true,
    ).context();
  });
  tearDown(() => root.deleteSync(recursive: true));
  Future<bool> publish(String version) => IosUpdateReadiness.publish(
    directory: () async => root,
    buildNumber: version,
    context: context,
  );
  test(
    'bounded post-admission export contains only safe status and correlation',
    () async {
      expect(await publish('2026103102'), true);
      final file = File('${root.path}/${IosUpdateReadiness.fileName}');
      final data = jsonDecode(file.readAsStringSync()) as Map;
      expect(data, {
        'kind': IosUpdateReadiness.kind,
        'schema': 1,
        'build_number': '2026103102',
        'bundle_id': 'org.simplegear.peerlinkapp',
        'storage_admitted': true,
        'identity_preserved': true,
        'operation_id': context.operationId,
      });
      expect(file.lengthSync(), lessThan(1024));
      expect(root.listSync().length, 1);
      expect(await publish('2026103103'), true);
      expect(jsonDecode(file.readAsStringSync())['build_number'], '2026103103');
      expect(jsonEncode(logs), contains(context.operationId));
      expect(jsonEncode(logs), contains('STORAGE_ADMISSION'));
    },
  );
  test('foreign file is preserved and failure is observable', () async {
    final file = File('${root.path}/${IosUpdateReadiness.fileName}')
      ..writeAsStringSync('PRIVATE_CANARY');
    expect(await publish('2026103102'), false);
    expect(file.readAsStringSync(), 'PRIVATE_CANARY');
    expect(jsonEncode(logs), isNot(contains('PRIVATE_CANARY')));
    expect(jsonEncode(logs), contains('invalid_envelope'));
  });
  test(
    'symlink export target is rejected without touching linked data',
    () async {
      final outside = File('${root.path}/original')
        ..writeAsStringSync('PRIVATE_CANARY');
      Link(
        '${root.path}/${IosUpdateReadiness.fileName}',
      ).createSync(outside.path);
      expect(await publish('2026103102'), false);
      expect(outside.readAsStringSync(), 'PRIVATE_CANARY');
      expect(jsonEncode(logs), contains('invalid_configuration'));
    },
  );
  test('invalid version creates no file or fallback', () async {
    expect(await publish('PRIVATE_CANARY'), false);
    expect(root.listSync(), isEmpty);
    expect(jsonEncode(logs), isNot(contains('PRIVATE_CANARY')));
    expect(jsonEncode(logs), contains('invalid_configuration'));
  });
  test(
    'filesystem failure retains safe reason without fallback or raw error',
    () async {
      final result = await IosUpdateReadiness.publish(
        directory: () async => throw const FileSystemException(
          'PRIVATE_CANARY',
          'PRIVATE_PATH',
          OSError('PRIVATE_OS_ERROR', 28),
        ),
        buildNumber: '2026103103',
        context: context,
      );
      expect(result, false);
      expect(root.listSync(), isEmpty);
      expect(jsonEncode(logs), contains('storage_full'));
      expect(jsonEncode(logs), isNot(contains('PRIVATE_')));
    },
  );
}
