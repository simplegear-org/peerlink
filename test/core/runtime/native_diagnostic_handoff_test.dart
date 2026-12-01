// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/platform/native_diagnostic_handoff.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  test('CallKit callback outcomes share one operation and export as calls', () {
    final lines = <String>[];
    final logger = DiagnosticLogger(
      console: (_) {},
      file: lines.add,
      enabled: (_) => true,
    );
    final context = logger.context();
    importNativeDiagnostics(logger, {
      'context': {
        'operation_id': context.operationId,
        'run_id': context.runId,
        'process_role': 'runner',
      },
      'events': [
        {
          'event_code': 'CALLKIT_REPORT',
          'stage': 'admission',
          'result': 'start',
          'reason_code': 'none',
        },
        {
          'event_code': 'CALLKIT_REPORT',
          'stage': 'completion',
          'result': 'deferred',
          'reason_code': 'blocked_caller',
        },
      ],
    });
    final events = lines.map(jsonDecode).toList();
    expect(events.map((event) => event['operation_id']).toSet(), {
      context.operationId,
    });
    expect(events.map((event) => event['component']).toSet(), {'calls'});
    expect(events.map((event) => event['reason_code']), [
      'none',
      'blocked_caller',
    ]);
  });
  test('optional foreground report has a safe typed outcome', () {
    final lines = <String>[];
    final logger = DiagnosticLogger(
      console: (_) {},
      file: lines.add,
      enabled: (_) => true,
    );
    final context = logger.context();
    importNativeDiagnostics(logger, {
      'context': {
        'operation_id': context.operationId,
        'run_id': context.runId,
        'process_role': 'runner',
      },
      'events': [
        {
          'event_code': 'CALLKIT_REPORT',
          'stage': 'completion',
          'result': 'deferred',
          'reason_code': 'call_presentation_in_app',
        },
      ],
    });
    final record = jsonDecode(lines.single) as Map;
    expect(record['operation_id'], context.operationId);
    expect(record['reason_code'], 'call_presentation_in_app');
    expect(record['component'], 'calls');
  });

  test(
    'native context, child and final result survive protected file export',
    () async {
      final root = await Directory.systemTemp.createTemp('native-diagnostic-');
      final console = <String>[];
      final owner = AppFileLogger.forTesting(root, console: console.add);
      try {
        final source = DiagnosticLogger(
          console: (_) {},
          file: (_) {},
          enabled: (_) => true,
        ).context().forProcess(DiagnosticProcessRole.nse);
        final context = importNativeDiagnostics(owner.diagnostics, {
          'context': {
            'operation_id': source.operationId,
            'run_id': source.runId,
            'process_role': 'nse',
          },
          'events': [
            {
              'event_code': 'NSE_RECEIVED',
              'stage': 'admission',
              'result': 'start',
              'reason_code': 'none',
            },
          ],
        })!;
        await context.trace(
          DiagnosticEventCode.nseRun,
          DiagnosticComponent.nse,
          DiagnosticStage.operation,
          () async {
            context.child().event(
              DiagnosticEventCode.storageAdmission,
              DiagnosticComponent.storage,
              DiagnosticStage.admission,
              DiagnosticResult.deferred,
              reason: DiagnosticReason.keychainUnavailable,
            );
          },
        );
        final exported = (await owner.readLog()).trim().split('\n');
        expect(exported, console);
        final records = exported.map((v) => jsonDecode(v) as Map).toList();
        expect(records.map((r) => r['run_id']).toSet(), {source.runId});
        expect(records.map((r) => r['process_role']).toSet(), {'nse'});
        expect(
          records.where((r) => r['parent_operation_id'] == source.operationId),
          hasLength(1),
        );
        expect(DiagnosticContext.current, isNull);
      } finally {
        await owner.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  test('native canaries and oversized envelopes fail closed in both sinks', () {
    const canaries = [
      'PeerID-CANARY',
      'plaintext-CANARY',
      'Bearer token-CANARY',
      'PRIVATE KEY-CANARY',
      'https://10.11.12.13/CANARY',
      'v=0 SDP-CANARY',
      'ice-ufrag:CANARY',
      '/private/CANARY',
      'keychain-item-CANARY',
      'Exception CANARY',
    ];
    final console = <String>[], file = <String>[];
    final logger = DiagnosticLogger(
      console: console.add,
      file: file.add,
      enabled: (_) => true,
    );
    final context = logger.context();
    final native = {
      'operation_id': context.operationId,
      'run_id': context.runId,
      'process_role': 'runner',
    };
    for (final canary in canaries) {
      for (final key in ['event_code', 'stage', 'result', 'reason_code']) {
        final event = <String, Object?>{
          'event_code': 'NATIVE_CALLBACK',
          'stage': 'operation',
          'result': 'failed',
          'reason_code': 'plugin_unavailable',
        };
        event[key] = canary;
        importNativeDiagnostics(logger, {
          'context': native,
          'events': [event],
        });
      }
      expect(logger.nativeContext({...native, 'operation_id': canary}), isNull);
      expect(logger.nativeContext({...native, 'run_id': canary}), isNull);
      expect(logger.nativeContext({...native, 'payload': canary}), isNull);
      logger.context().event(
        DiagnosticEventCode.storageOpen,
        DiagnosticComponent.storage,
        DiagnosticStage.admission,
        DiagnosticResult.failed,
        reason: classifyDiagnosticError(StateError(canary)),
      );
    }
    expect(
      importNativeDiagnostics(logger, {
        'context': native,
        'events': List.filled(65, {}),
      }),
      isNull,
    );
    expect(console, file);
    for (final canary in canaries) {
      expect(file.join(), isNot(contains(canary)));
    }
    expect(file, hasLength(canaries.length));
  });
}
