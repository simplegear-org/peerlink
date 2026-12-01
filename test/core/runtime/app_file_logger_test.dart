import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void emit(AppFileLogger logger) => logger.diagnostics.context().event(
  DiagnosticEventCode.storageAdmission,
  DiagnosticComponent.storage,
  DiagnosticStage.admission,
  DiagnosticResult.success,
);

Future<void> withLogger(
  Future<void> Function(AppFileLogger, Directory, List<Timer>) action, {
  IOSink Function(File)? sinkFactory,
}) async {
  final root = await Directory.systemTemp.createTemp('logger-lifecycle-');
  final timers = <Timer>[];
  final logger = AppFileLogger.forTesting(
    root,
    console: (_) {},
    sinkFactory: sinkFactory,
  );
  try {
    await runZoned(
      () => action(logger, root, timers),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          timers.add(timer);
          return timer;
        },
      ),
    );
  } finally {
    await logger.dispose();
    await root.delete(recursive: true);
  }
}

void main() {
  test('flush drains queued writes and cancels their delayed timer', () async {
    await withLogger((logger, root, timers) async {
      emit(logger);
      await logger.flush();
      expect(timers, isNotEmpty);
      expect(timers.where((timer) => timer.isActive), isEmpty);
      expect(
        File('${root.path}/logs/app-v2.log').readAsStringSync(),
        contains('STORAGE_ADMISSION'),
      );
    });
  });

  test('readLog drains earlier writes without leaving a timer', () async {
    await withLogger((logger, root, timers) async {
      emit(logger);
      expect(await logger.readLog(), contains('STORAGE_ADMISSION'));
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });
  });

  test('export path flushes earlier writes without leaving a timer', () async {
    await withLogger((logger, root, timers) async {
      emit(logger);
      final path = await logger.getLogFilePath();
      expect(File(path!).readAsStringSync(), contains('STORAGE_ADMISSION'));
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });
  });

  test(
    'interleaved append and flush preserve order and final barrier',
    () async {
      await withLogger((logger, root, timers) async {
        final barriers = <Future<void>>[];
        for (var i = 0; i < 80; i++) {
          emit(logger);
          barriers.add(logger.flush());
        }
        await Future.wait(barriers);
        final records = (await logger.readLog()).trim().split('\n');
        expect(records, hasLength(80));
        expect(
          records.map((r) => jsonDecode(r)['operation_id']).toSet(),
          hasLength(80),
        );
        expect(logger.failedWrites, 0);
        expect(timers.where((timer) => timer.isActive), isEmpty);
      });
    },
  );

  test('repeated startup and dispose drains accepted writes', () async {
    await withLogger((logger, root, timers) async {
      for (var i = 0; i < 3; i++) {
        await Future.wait([logger.initialize(), logger.initialize()]);
        emit(logger);
        await logger.dispose();
        expect(timers.where((timer) => timer.isActive), isEmpty);
      }
      expect((await logger.readLog()).trim().split('\n'), hasLength(3));
      await logger.dispose();
      await logger.dispose();
      expect(logger.failedWrites, 0);
    });
  });

  test('dispose serializes close with a subsequent append', () async {
    await withLogger((logger, root, timers) async {
      emit(logger);
      final closing = logger.dispose();
      emit(logger);
      await closing;
      await logger.flush();
      expect((await logger.readLog()).trim().split('\n'), hasLength(2));
      expect(logger.failedWrites, 0);
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });
  });

  test(
    'initialization failure retries without poisoning writer queue',
    () async {
      await withLogger((logger, root, timers) async {
        final blocker = File('${root.path}/logs')..writeAsStringSync('fixture');
        await expectLater(
          logger.initialize(),
          throwsA(isA<FileSystemException>()),
        );
        emit(logger);
        await logger.flush();
        expect(logger.failedWrites, greaterThan(0));
        expect(timers.where((timer) => timer.isActive), isEmpty);
        await blocker.delete();
        emit(logger);
        final text = await logger.readLog();
        expect(text, contains('STORAGE_ADMISSION'));
        expect(text, contains('"reason_code":"write_failure"'));
        expect(text, isNot(contains(root.path)));
        expect(timers.where((timer) => timer.isActive), isEmpty);
      });
    },
  );

  test('unavailable root fails closed and later recovers', () async {
    await withLogger((logger, root, timers) async {
      await root.delete();
      final blocker = File(root.path)..writeAsStringSync('protected fixture');
      emit(logger);
      await logger.flush();
      expect(logger.failedWrites, 1);
      expect(blocker.readAsStringSync(), 'protected fixture');
      expect(timers.where((timer) => timer.isActive), isEmpty);
      await blocker.delete();
      await root.create();
      emit(logger);
      expect(await logger.readLog(), contains('"reason_code":"write_failure"'));
    });
  });

  test('clear drains writes and cancels delayed timer', () async {
    await withLogger((logger, root, timers) async {
      emit(logger);
      await logger.clear();
      expect(await logger.readLog(), isEmpty);
      expect(timers.where((timer) => timer.isActive), isEmpty);
      emit(logger);
      await logger.clearAll();
      expect(await logger.readLog(), isEmpty);
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });
  });

  test('rotation preserves records, caps archives and cancels timer', () async {
    var opens = 0;
    await withLogger(
      (logger, root, timers) async {
        final logs = Directory('${root.path}/logs')..createSync();
        for (var i = 0; i < 7; i++) {
          File('${logs.path}/app-v2_$i.log').writeAsStringSync('archive');
        }
        File(
          '${logs.path}/app-v2.log',
        ).writeAsBytesSync(List<int>.filled(1024 * 1024, 32));
        emit(logger);
        final text = await logger.readLog();
        expect(text, contains('STORAGE_ADMISSION'));
        expect(
          logs.listSync().whereType<File>().where(
            (f) => f.uri.pathSegments.last.startsWith('app-v2_'),
          ),
          hasLength(5),
        );
        expect(logger.failedWrites, 0);
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
      sinkFactory: (file) {
        opens++;
        return file.openWrite(mode: FileMode.append);
      },
    );
    expect(opens, 1, reason: 'Initial rotation must not open a second sink');
  });

  test(
    'asynchronous sink failure recovers and exports safe health once',
    () async {
      final root = await Directory.systemTemp.createTemp('logger-sink-fault-');
      var opens = 0;
      final logger = AppFileLogger.forTesting(
        root,
        console: (_) {},
        // Opening a directory as a file fails asynchronously through IOSink.done.
        sinkFactory: (file) => (++opens == 1 ? File(file.parent.path) : file)
            .openWrite(mode: FileMode.append),
      );
      try {
        emit(logger);
        await logger.flush();
        expect(logger.failedWrites, greaterThan(0));
        emit(logger);
        final text = await logger.readLog();
        expect(text, contains('STORAGE_ADMISSION'));
        final health = text
            .trim()
            .split('\n')
            .map(jsonDecode)
            .where((r) => r['event_code'] == 'LOGGER_HEALTH')
            .single;
        expect(health['reason_code'], 'write_failure');
        expect(health['count'], greaterThan(0));
        expect(text, isNot(contains(root.path)));
        expect(text, isNot(contains('FileSystemException')));
        expect(await logger.readLog(), text);
        expect(opens, 2);
      } finally {
        await logger.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  tearDown(() async {
    await AppFileLogger.setLogLevel(AppLogLevel.verbose, persist: false);
  });

  test(
    'retired cleanup removes fixed log names, preserves live and unrelated files',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-log-policy-',
      );
      final backup = Directory('${root.path}.pre-migration-v1');
      try {
        final live = File('${root.path}/logs/app.log');
        live.parent.createSync(recursive: true);
        live.writeAsStringSync('live');
        final retired = File('${backup.path}/logs/app.log');
        retired.parent.createSync(recursive: true);
        retired.writeAsStringSync('retired');
        final rotated = File('${retired.parent.path}/app_123.log')
          ..writeAsStringSync('retired');
        final other = File('${retired.parent.path}/other.txt')
          ..writeAsStringSync('keep');
        final sanitized = File(
          '${retired.parent.path}/app-v2.log',
        )..writeAsStringSync('event=diagnostic category=runtime failure=false');
        final external = File('${root.path}/external.log')
          ..writeAsStringSync('external');
        final link = Link('${retired.parent.path}/app_456.log')
          ..createSync(external.path);
        await AppFileLogger.cleanupRetiredLogs(root);
        expect(retired.existsSync(), isFalse);
        expect(rotated.existsSync(), isFalse);
        expect(live.readAsStringSync(), 'live');
        expect(other.readAsStringSync(), 'keep');
        expect(sanitized.existsSync(), isTrue);
        expect(external.readAsStringSync(), 'external');
        expect(link.existsSync(), isTrue);
        await AppFileLogger.cleanupRetiredLogs(root);
      } finally {
        await root.delete(recursive: true);
        if (backup.existsSync()) await backup.delete(recursive: true);
      }
    },
  );

  test(
    'retired cleanup skips symlinked ancestors without blocking logging',
    () async {
      final root = await Directory.systemTemp.createTemp('peerlink-log-link-');
      final backup = Directory('${root.path}.pre-migration-v1');
      try {
        final external = File('${root.path}/external/logs/app.log');
        external.parent.createSync(recursive: true);
        external.writeAsStringSync('external');
        final link = Link(backup.path)..createSync('${root.path}/external');
        await AppFileLogger.cleanupRetiredLogs(root);
        expect(external.readAsStringSync(), 'external');
        await link.delete();
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test('relay media diagnostics remain enabled in errors-only mode', () async {
    await AppFileLogger.setLogLevel(AppLogLevel.errorsOnly, persist: false);

    expect(
      AppFileLogger.shouldLog('[chat_media] message-persist-success'),
      isTrue,
    );
    expect(
      AppFileLogger.shouldLog('[relay_media] relay-download-progress'),
      isTrue,
    );
    expect(AppFileLogger.shouldLog('[invite] event=invite_completed'), isTrue);
    expect(AppFileLogger.shouldLog('[chat] ordinary success'), isFalse);
  });
}
