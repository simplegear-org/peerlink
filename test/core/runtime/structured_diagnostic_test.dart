// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as legacy;
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:sqlite3/sqlite3.dart';

class _Poison implements Exception {
  @override
  String toString() => throw StateError('Exception must never be stringified');
}

void main() {
  test(
    'bounded trace retains typed checkpoint and reason without changing stop',
    () async {
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
      ).context();
      const stopped = InboundStopped(
        InboundRunStatus.retryRequired,
        reason: DiagnosticReason.groupKeyUnavailable,
      );
      await expectLater(
        context.trace<void>(
          DiagnosticEventCode.chatInboundAdmission,
          DiagnosticComponent.chat,
          DiagnosticStage.read,
          () async => throw stopped,
          checkpoint: DiagnosticCheckpoint.chatGroupKey,
        ),
        throwsA(same(stopped)),
      );
      final records = lines.map((s) => jsonDecode(s) as Map).toList();
      expect(records.map((r) => r['result']), ['start', 'deferred']);
      expect(
        records.every(
          (r) =>
              r['checkpoint'] == 'chat_group_key' &&
              r['operation_id'] == context.operationId,
        ),
        true,
      );
      expect(records.last['reason_code'], 'group_key_unavailable');
      for (final status in InboundRunStatus.values) {
        expect(
          classifyDiagnosticError(InboundStopped(status)),
          inboundStatusReason(status),
        );
      }
      expect(
        classifyDiagnosticError(
          StateError('Group metadata exceeds bounded admission'),
        ),
        DiagnosticReason.boundedStateLimitExceeded,
      );
      expect(
        classifyDiagnosticError(
          StateError('Group state requires foreground recovery'),
        ),
        DiagnosticReason.migrationDeferred,
      );
    },
  );
  test('admission guards have distinct sanitized reason codes', () {
    const failures = <String, DiagnosticReason>{
      'Inconsistent canonical storage state':
          DiagnosticReason.canonicalStateInconsistent,
      'Canonical key exists without storage evidence':
          DiagnosticReason.canonicalEvidenceMissing,
      'Conflicting canonical roots': DiagnosticReason.canonicalRootsConflicting,
      'Ambiguous legacy storage roots': DiagnosticReason.legacyRootsAmbiguous,
    };
    for (final entry in failures.entries) {
      expect(classifyDiagnosticError(StateError(entry.key)), entry.value);
    }
    expect(
      classifyDiagnosticError(StateError('private-secret-or-path')),
      DiagnosticReason.unclassifiedError,
    );
    final exported = <String>[];
    final context = DiagnosticLogger(
      console: (_) {},
      file: exported.add,
      enabled: (_) => true,
    ).context();
    for (final failure in failures.keys) {
      context.event(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.admission,
        DiagnosticResult.failed,
        reason: classifyDiagnosticError(StateError(failure)),
      );
    }
    final records = exported.map((line) => jsonDecode(line) as Map).toList();
    expect(records.map((r) => r['reason_code']).toSet().length, 4);
    expect(records.every((r) => r['event_code'] == 'STORAGE_ADMISSION'), true);
    expect(exported.join(), isNot(contains('private-secret-or-path')));
    expect(exported.join(), isNot(contains('Inconsistent canonical')));
  });
  test('media bootstrap guards retain typed key and schema reasons', () {
    const failures = <String, DiagnosticReason>{
      'Canonical database key unavailable':
          DiagnosticReason.keychainUnavailable,
      'Canonical media key unavailable': DiagnosticReason.keychainUnavailable,
      'Invalid media key': DiagnosticReason.keychainUnavailable,
      'Canonical media requires foreground migration':
          DiagnosticReason.migrationDeferred,
    };
    for (final entry in failures.entries) {
      expect(classifyDiagnosticError(StateError(entry.key)), entry.value);
    }
  });
  test(
    'missing storage file exports a reason without raw error or path',
    () async {
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
      ).context();
      const error = FileSystemException(
        'private-error-sentinel',
        '/private-path-sentinel',
        OSError('private-os-sentinel', 2),
      );
      await expectLater(
        context.trace<void>(
          DiagnosticEventCode.relocationStarted,
          DiagnosticComponent.storage,
          DiagnosticStage.operation,
          () async => throw error,
        ),
        throwsA(same(error)),
      );
      expect((jsonDecode(lines.last) as Map)['reason_code'], 'not_found');
      expect(lines.join(), isNot(contains('sentinel')));
      expect(
        (jsonDecode(lines.first) as Map)['operation_id'],
        (jsonDecode(lines.last) as Map)['operation_id'],
      );
    },
  );
  test('quiesced relocation never reopens the file writer', () async {
    final root = await Directory.systemTemp.createTemp('diagnostic-quiesced-');
    final owner = AppFileLogger.forTesting(root, console: (_) {});
    try {
      await owner.withFileWritesSuspended(() async {
        owner.diagnostics.context().event(
          DiagnosticEventCode.relocationStarted,
          DiagnosticComponent.storage,
          DiagnosticStage.operation,
          DiagnosticResult.start,
        );
        await owner.flush();
        expect(root.listSync(), isEmpty);
      });
      expect(owner.deferredWrites, 1);
      owner.diagnostics.context().event(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.admission,
        DiagnosticResult.success,
      );
      expect(await owner.readLog(), contains('LOGGER_HEALTH'));
    } finally {
      await owner.dispose();
      await root.delete(recursive: true);
    }
  });
  test('versioned schema, bounded allowlist, severity and identical sinks', () {
    final console = <String>[], file = <String>[];
    for (final minimum in DiagnosticLevel.values) {
      final logger = DiagnosticLogger(
        console: console.add,
        file: file.add,
        enabled: (level) => level.index >= minimum.index,
      );
      final context = logger.context();
      for (final level in DiagnosticLevel.values) {
        context.event(
          DiagnosticEventCode.relayAttempt,
          DiagnosticComponent.relay,
          DiagnosticStage.upload,
          DiagnosticResult.failed,
          level: level,
          reason: DiagnosticReason.httpFailure,
          endpointSlot: 2,
          httpStatus: 503,
          attempt: -8,
          candidates: 3,
          retryable: true,
          elapsed: const Duration(days: 99),
        );
      }
      expect(console, file);
      final records = console.map((line) => jsonDecode(line) as Map).toList();
      expect(records, hasLength(4 - minimum.index));
      for (final record in records) {
        expect(record['schema_version'], 1);
        expect(record['event_code'], 'RELAY_ATTEMPT');
        expect(record['reason_code'], 'http_failure');
        expect(record['endpoint_slot'], 'relay-2');
        expect(record['operation_id'], matches(r'^[0-9a-f]{32}$'));
        expect(record['run_id'], matches(r'^[0-9a-f]{32}$'));
        expect(record['attempt'], 1);
        expect(record['elapsed_ms'], 99999999);
      }
      console.clear();
      file.clear();
    }
  });

  test(
    'async correlation, parent propagation and concurrent isolation',
    () async {
      final lines = <String>[];
      final logger = DiagnosticLogger(
        console: (_) {},
        file: lines.add,
        enabled: (_) => true,
      );
      final roots = [logger.context(), logger.context()];
      await Future.wait(
        roots.map(
          (root) => root.trace(
            DiagnosticEventCode.chatSend,
            DiagnosticComponent.chat,
            DiagnosticStage.operation,
            () async {
              await Future<void>.delayed(Duration.zero);
              expect(DiagnosticContext.current, same(root));
              await root.child().trace(
                DiagnosticEventCode.relayDispatch,
                DiagnosticComponent.relay,
                DiagnosticStage.dispatch,
                () async {},
              );
            },
          ),
        ),
      );
      expect(DiagnosticContext.current, isNull);
      final records = lines.map((line) => jsonDecode(line) as Map).toList();
      for (final root in roots) {
        expect(
          records.where((r) => r['operation_id'] == root.operationId),
          hasLength(2),
        );
        expect(
          records.where((r) => r['parent_operation_id'] == root.operationId),
          hasLength(2),
        );
      }
      expect(roots.first.operationId, isNot(roots.last.operationId));
    },
  );

  test(
    'legacy wrapper reaches both sinks and never serializes private values',
    () async {
      final console = <String>[], file = <String>[];
      final logger = DiagnosticLogger(
        console: console.add,
        file: file.add,
        enabled: (_) => true,
      );
      await AppFileLogger.setLogLevel(AppLogLevel.verbose, persist: false);
      const canary =
          'PRIVATE_message_token_peer_10.0.0.1_/private/path_https://secret';
      await logger.context().run(() async {
        legacy.log(
          canary,
          error: _Poison(),
          stackTrace: StackTrace.fromString(canary),
        );
        AppFileLogger.log('[media] $canary', name: canary);
        await expectLater(
          AppFileLogger.context.trace<void>(
            DiagnosticEventCode.mediaEncrypt,
            DiagnosticComponent.media,
            DiagnosticStage.encrypt,
            () => throw _Poison(),
          ),
          throwsA(isA<_Poison>()),
        );
      });
      expect(console, file);
      expect(file.join(), isNot(contains('PRIVATE')));
      expect(file.first, contains('event_code=UNCLASSIFIED_EVENT'));
      expect(file.last, contains('unclassified_error'));
      expect(file.last, contains('"stage":"encrypt"'));
    },
  );

  test('sink failure and recursion do not affect the independent sink', () {
    final file = <String>[];
    late DiagnosticContext context;
    final logger = DiagnosticLogger(
      console: (_) {
        context.event(
          DiagnosticEventCode.loggerHealth,
          DiagnosticComponent.runtime,
          DiagnosticStage.operation,
          DiagnosticResult.failed,
        );
        throw _Poison();
      },
      file: file.add,
      enabled: (_) => true,
    );
    context = logger.context();
    context.event(
      DiagnosticEventCode.chatSend,
      DiagnosticComponent.chat,
      DiagnosticStage.operation,
      DiagnosticResult.start,
    );
    expect(file, hasLength(1));
  });

  test(
    'file permission and SQLite full reasons remain distinct and private',
    () {
      for (final code in [1, 13, 28]) {
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: (_) {},
          file: lines.add,
          enabled: (_) => true,
        ).context();
        context.event(
          DiagnosticEventCode.storageOpen,
          DiagnosticComponent.storage,
          DiagnosticStage.operation,
          DiagnosticResult.failed,
          reason: classifyDiagnosticError(
            FileSystemException(
              'PRIVATE error',
              '/PRIVATE/path',
              OSError('PRIVATE', code),
            ),
          ),
        );
        expect(
          lines.single,
          contains(code == 28 ? 'storage_full' : 'permission_denied'),
        );
        expect(lines.single, isNot(contains('PRIVATE')));
      }
      expect(
        classifyDiagnosticError(
          SqliteException(extendedResultCode: 13, message: 'PRIVATE SQL'),
        ),
        DiagnosticReason.storageFull,
      );
    },
  );

  test('real SQLite BUSY, LOCKED and transport failure classification', () {
    final root = Directory.systemTemp.createTempSync('diagnostic-sql-');
    final first = sqlite3.open('${root.path}/fixture.sqlite');
    final second = sqlite3.open('${root.path}/fixture.sqlite');
    try {
      first.execute('CREATE TABLE fixture (value TEXT)');
      first.execute('BEGIN IMMEDIATE');
      try {
        second.execute("INSERT INTO fixture VALUES ('PRIVATE')");
        fail('Expected writer contention');
      } on SqliteException catch (error) {
        expect(classifyDiagnosticError(error), DiagnosticReason.databaseBusy);
      }
      first.execute('ROLLBACK');
      final statement = first.prepare('SELECT * FROM sqlite_master');
      final cursor = statement.selectCursor();
      expect(cursor.moveNext(), isTrue);
      try {
        first.execute('DROP TABLE fixture');
        fail('Expected locked table');
      } on SqliteException catch (error) {
        expect(classifyDiagnosticError(error), DiagnosticReason.databaseLocked);
      } finally {
        statement.close();
      }
      expect(
        classifyDiagnosticError(TimeoutException('PRIVATE')),
        DiagnosticReason.networkTimeout,
      );
      expect(
        classifyDiagnosticError(const SocketException('PRIVATE')),
        DiagnosticReason.socketFailure,
      );
      expect(
        classifyDiagnosticError(_Poison()),
        DiagnosticReason.unclassifiedError,
      );
    } finally {
      second.close();
      first.close();
      root.deleteSync(recursive: true);
    }
  });

  test(
    'bounded real file queue, flush, rotation and write failure recovery',
    () async {
      final root = await Directory.systemTemp.createTemp('diagnostic-file-');
      final console = <String>[];
      final owner = AppFileLogger.forTesting(root, console: console.add);
      final context = owner.diagnostics.context();
      void emit() => context.event(
        DiagnosticEventCode.relayUpload,
        DiagnosticComponent.relay,
        DiagnosticStage.upload,
        DiagnosticResult.failed,
        reason: DiagnosticReason.networkTimeout,
      );
      try {
        for (var i = 0; i < 300; i++) {
          emit();
        }
        await owner.flush();
        expect(owner.droppedWrites, 44);
        final exported = (await owner.readLog()).trim().split('\n');
        expect(
          exported.where((line) => !line.contains('LOGGER_HEALTH')),
          console.take(256).toList(),
        );
        final health = exported
            .map((line) => jsonDecode(line) as Map)
            .where((r) => r['event_code'] == 'LOGGER_HEALTH')
            .single;
        expect(health['reason_code'], 'queue_full');
        expect(health['count'], 44);
        for (var batch = 0; batch < 14; batch++) {
          for (var i = 0; i < 250; i++) {
            emit();
          }
          await owner.flush();
        }
        expect(
          root
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.contains('app-v2_')),
          isNotEmpty,
        );
        expect(owner.failedWrites, 0);
      } finally {
        await owner.dispose();
        await root.delete(recursive: true);
      }

      final bad = await Directory.systemTemp.createTemp('diagnostic-denied-');
      final blocker = File('${bad.path}/logs')..writeAsStringSync('fixture');
      final failed = AppFileLogger.forTesting(bad, console: (_) {});
      try {
        await expectLater(failed.clear(), throwsA(isA<FileSystemException>()));
        failed.diagnostics.context().event(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          DiagnosticResult.failed,
        );
        await failed.flush();
        expect(failed.failedWrites, greaterThan(0));
        expect(bad.listSync(), hasLength(1));
        await blocker.delete();
        failed.diagnostics.context().event(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          DiagnosticResult.success,
        );
        final recovered = await failed.readLog();
        expect(recovered, contains('STORAGE_ADMISSION'));
        expect(recovered, contains('"reason_code":"write_failure"'));
        final healthCount = recovered.split('LOGGER_HEALTH').length;
        await failed.flush();
        expect(
          (await failed.readLog()).split('LOGGER_HEALTH').length,
          healthCount,
        );
      } finally {
        await failed.dispose();
        await bad.delete(recursive: true);
      }
    },
  );

  test(
    'protected export retains NSE archive and current log with bounded allowlist',
    () async {
      final root = await Directory.systemTemp.createTemp('log-export-');
      final lines = <String>[];
      final owner = AppFileLogger.forTesting(root, console: lines.add);
      try {
        await owner.initialize();
        final logs = Directory('${root.path}/logs');
        for (var i = 0; i < 5; i++) {
          await File(
            '${logs.path}/app-v2_${1700000000000 + i}.log',
          ).writeAsString(
            i == 0 ? 'SYNTHETIC_NSE_EVIDENCE' : 'synthetic archive $i',
          );
        }
        await File(
          '${logs.path}/untrusted.log',
        ).writeAsString('PRIVATE_CANARY');
        final before = <String, String>{
          for (final file in logs.listSync().whereType<File>())
            if (file.path.contains('app-v2_'))
              file.path: await file.readAsString(),
        };
        final paths = await owner.exportLogFilePaths();
        expect(paths.length, 6);
        expect(paths.last, endsWith('/app-v2.log'));
        expect(
          await File(paths.first).readAsString(),
          'SYNTHETIC_NSE_EVIDENCE',
        );
        expect(paths.any((path) => path.endsWith('untrusted.log')), isFalse);
        for (final entry in before.entries) {
          expect(await File(entry.key).readAsString(), entry.value);
        }
        final events = lines
            .map((line) => jsonDecode(line) as Map)
            .where((r) => r['checkpoint'] == 'diagnostic_export')
            .toList();
        expect(events.map((r) => r['result']), ['start', 'success']);
        expect(events.map((r) => r['operation_id']).toSet().length, 1);
        expect(lines.join(), isNot(contains(root.path)));
        expect(lines.join(), isNot(contains('PRIVATE_CANARY')));
      } finally {
        await owner.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'share hands off uniquely named snapshots and removes a cancelled batch',
    () async {
      final root = await Directory.systemTemp.createTemp('log-names-');
      final lines = <String>[];
      final owner = AppFileLogger.forTesting(root, console: lines.add);
      try {
        await owner.initialize();
        for (var i = 0; i < 2; i++) {
          await File(
            '${root.path}/logs/app-v2_$i.log',
          ).writeAsString('archive $i');
        }
        late List<String> snapshots;
        await owner.shareLogFiles('A_-b5PRIVATE', (paths) async {
          snapshots = paths;
          final names = paths
              .map((p) => File(p).uri.pathSegments.last)
              .toList();
          expect(
            names.last,
            matches(r'^A_-b5_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.log$'),
          );
          final stem = names.last.substring(0, names.last.length - 4);
          expect(names, [
            '${stem}_archive-1.log',
            '${stem}_archive-2.log',
            '$stem.log',
          ]);
          expect(await File(paths[0]).readAsString(), 'archive 0');
          expect(await File(paths[1]).readAsString(), 'archive 1');
          expect(
            await File(paths[2]).readAsString(),
            contains('diagnostic_export'),
          );
          return false;
        });
        expect(await File(snapshots.first).parent.exists(), isFalse);
        final events = lines
            .map((s) => jsonDecode(s) as Map)
            .where((e) => e['checkpoint'] == 'diagnostic_export')
            .toList();
        expect(events.map((e) => e['operation_id']).toSet(), hasLength(1));
        expect(
          events.where((e) => e['stage'] == 'dispatch').last['reason_code'],
          'cancelled',
        );
        expect(lines.join(), isNot(contains('A_-b5')));
        final interrupted = await File(snapshots.first).parent.create();
        await File('${interrupted.path}/retained.log').writeAsString('fixture');
        await owner.clearAll();
        expect(await interrupted.exists(), isFalse);
      } finally {
        await owner.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'share failure cleans named files and records a sanitized reason',
    () async {
      final root = await Directory.systemTemp.createTemp('log-handoff-');
      final lines = <String>[];
      final owner = AppFileLogger.forTesting(root, console: lines.add);
      try {
        late File snapshot;
        await expectLater(
          owner.shareLogFiles('../', (paths) async {
            snapshot = File(paths.single);
            expect(snapshot.uri.pathSegments.last, startsWith('unknown_'));
            throw const FileSystemException(
              'PRIVATE_CANARY',
              '',
              OSError('', 13),
            );
          }),
          throwsA(isA<FileSystemException>()),
        );
        expect(await snapshot.parent.exists(), isFalse);
        final events = lines.map((s) => jsonDecode(s) as Map);
        expect(
          events.where((e) => e['stage'] == 'dispatch').last['reason_code'],
          'permission_denied',
        );
        expect(lines.join(), isNot(contains('PRIVATE_CANARY')));
      } finally {
        await owner.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'export refuses symlink archives and oversized files without reading secrets',
    () async {
      for (final symlink in [true, false]) {
        final root = await Directory.systemTemp.createTemp(
          'log-export-denied-',
        );
        final lines = <String>[];
        final owner = AppFileLogger.forTesting(root, console: lines.add);
        try {
          await owner.initialize();
          final archive = '${root.path}/logs/app-v2_1700000000000.log';
          if (symlink) {
            final secret = await File(
              '${root.path}/private.txt',
            ).writeAsString('PRIVATE_CANARY');
            await Link(archive).create(secret.path);
          } else {
            final file = await File(archive).open(mode: FileMode.write);
            await file.truncate(2 * 1024 * 1024 + 1);
            await file.close();
          }
          await expectLater(owner.exportLogFilePaths(), throwsStateError);
          final events = lines
              .map((line) => jsonDecode(line) as Map)
              .where((r) => r['checkpoint'] == 'diagnostic_export')
              .toList();
          expect(events.last['result'], 'failed');
          expect(
            events.last['reason_code'],
            symlink ? 'invalid_canonical_root' : 'bounded_state_limit_exceeded',
          );
          expect(lines.join(), isNot(contains(root.path)));
          expect(lines.join(), isNot(contains('PRIVATE_CANARY')));
        } finally {
          await owner.dispose();
          await root.delete(recursive: true);
        }
      }
    },
  );

  test(
    'quiesced shared export reads retained files without private fallback',
    () async {
      final sandbox = await Directory.systemTemp.createTemp(
        'shared-log-export-',
      );
      final canonical = await sandbox.resolveSymbolicLinks();
      final private = await Directory('$canonical/private').create();
      final shared = await Directory('$canonical/shared').create();
      final owner = AppFileLogger.forTesting(private, console: (_) {});
      try {
        await owner.bindSharedRoot(shared);
        await owner.exportLogFilePaths();
        final archive = await File(
          '${shared.path}/logs/app-v2_1700000000000.log',
        ).writeAsString('SYNTHETIC_NSE');
        await owner.unbindSharedRoot(shared);
        final before = <String, String>{
          for (final file in shared.listSync(recursive: true).whereType<File>())
            file.path: await file.readAsString(),
        };
        expect(await owner.exportLogFilePaths(), contains(archive.path));
        expect(await private.list().isEmpty, isTrue);
        for (final entry in before.entries) {
          expect(await File(entry.key).readAsString(), entry.value);
        }
      } finally {
        await owner.dispose();
        await sandbox.delete(recursive: true);
      }
    },
  );
}
