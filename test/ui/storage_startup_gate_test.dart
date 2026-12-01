// SPDX-License-Identifier: MPL-2.0
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_migration_progress.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/ui/localization/app_language.dart';
import 'package:peerlink/ui/localization/app_strings.dart';
import 'package:peerlink/ui/widgets/storage_startup_gate.dart';

void main() {
  testWidgets(
    'pre-root failure shows safe reason and operation without a log',
    (tester) async {
      final context = DiagnosticLogger(
        console: (_) {},
        file: (_) {},
        enabled: (_) => true,
      ).context();
      final diagnostic = DiagnosticFailureDetails(
        context: context,
        eventCode: DiagnosticEventCode.storageRoot,
        stage: DiagnosticStage.root,
        reason: DiagnosticReason.permissionDenied,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: StorageStartupGate(
            progress: null,
            failed: true,
            ready: true,
            diagnostic: diagnostic,
            onRetry: () {},
            readyBuilder: (_) => const Text('Chat'),
            waitingBuilder: (_) => const Text('Waiting'),
          ),
        ),
      );
      expect(find.textContaining('permission_denied'), findsOneWidget);
      expect(find.textContaining(context.operationId), findsOneWidget);
      expect(find.text('Chat'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'overall percentage and file/byte counters survive layout recreation',
    (tester) async {
      for (final size in [const Size(320, 480), const Size(640, 320)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(
          MaterialApp(
            home: StorageStartupGate(
              progress: const StorageMigrationProgress(
                StorageMigrationStage.transfer,
                overallFraction: .42,
                mediaFiles: 2,
                mediaTotalFiles: 5,
                mediaBytes: 2048,
                mediaTotalBytes: 8192,
              ),
              failed: false,
              ready: true,
              onRetry: () {},
              readyBuilder: (_) => const Text('Chat'),
              waitingBuilder: (_) => const Text('Waiting'),
            ),
          ),
        );
        expect(find.text('42%'), findsOneWidget);
        expect(find.textContaining('осталось 3'), findsOneWidget);
        expect(find.textContaining('2048 из 8192'), findsOneWidget);
        expect(find.text('Chat'), findsNothing);
        expect(tester.takeException(), isNull);
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    },
  );
  testWidgets(
    'ordinary startup waits without migration UI; unreadable journal shows retry',
    (tester) async {
      var chatBuilds = 0;
      Future<void> pump({required bool failed, required bool ready}) =>
          tester.pumpWidget(
            MaterialApp(
              home: StorageStartupGate(
                progress: null,
                failed: failed,
                ready: ready,
                onRetry: () {},
                readyBuilder: (_) {
                  chatBuilds++;
                  return const Text('Chat');
                },
                waitingBuilder: (_) => const Text('Waiting'),
              ),
            ),
          );
      await pump(failed: false, ready: false);
      expect(find.text('Waiting'), findsOneWidget);
      expect(find.text('Подготавливаем защищённое хранилище'), findsNothing);
      expect(chatBuilds, 0);
      await pump(failed: true, ready: true);
      expect(find.text('Повторить'), findsOneWidget);
      expect(chatBuilds, 0);
      await pump(failed: false, ready: true);
      expect(find.text('Chat'), findsOneWidget);
    },
  );
  for (final stage in StorageMigrationStage.values.where(
    (s) => s != StorageMigrationStage.complete,
  )) {
    testWidgets(
      '$stage blocks lazy Chat builder, including failed/retry state',
      (tester) async {
        var chatBuilds = 0;
        var retries = 0;
        Widget app(bool failed) => MaterialApp(
          home: StorageStartupGate(
            progress: StorageMigrationProgress(stage, completed: 2, total: 8),
            failed: failed,
            ready: true,
            onRetry: () => retries++,
            readyBuilder: (_) {
              chatBuilds++;
              return const Text('Chat');
            },
            waitingBuilder: (_) => const Text('Waiting'),
          ),
        );
        await tester.pumpWidget(app(false));
        expect(chatBuilds, 0);
        expect(find.text('Chat'), findsNothing);
        expect(
          find.text('Подготавливаем защищённое хранилище'),
          findsOneWidget,
        );
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          isNull,
        );
        expect(find.textContaining('%'), findsNothing);
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(chatBuilds, 0);
        await tester.pumpWidget(app(true));
        await tester.tap(find.text('Повторить'));
        expect(retries, 1);
        expect(chatBuilds, 0);
        await tester.pumpWidget(app(false));
        expect(find.byType(ElevatedButton), findsNothing);
      },
    );
  }

  testWidgets(
    'complete still waits for successful bootstrap; failure keeps blocking',
    (tester) async {
      var builds = 0;
      Future<void> pump(bool ready, bool failed) => tester.pumpWidget(
        MaterialApp(
          home: StorageStartupGate(
            progress: const StorageMigrationProgress(
              StorageMigrationStage.complete,
            ),
            failed: failed,
            ready: ready,
            onRetry: () {},
            readyBuilder: (_) {
              builds++;
              return const Text('Chat');
            },
            waitingBuilder: (_) => const Text('Waiting'),
          ),
        ),
      );
      await pump(false, false);
      expect(builds, 0);
      await pump(true, true);
      expect(builds, 0);
      await pump(true, false);
      expect(find.text('Chat'), findsOneWidget);
      expect(builds, 1);
    },
  );

  testWidgets(
    'unknown workload uses indeterminate progress, small screen fits',
    (tester) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: StorageStartupGate(
            progress: const StorageMigrationProgress(
              StorageMigrationStage.analysis,
            ),
            failed: false,
            ready: false,
            onRetry: () {},
            readyBuilder: (_) => const Text('Chat'),
            waitingBuilder: (_) => const Text('Waiting'),
          ),
        ),
      );
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        isNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('migration copy is localized in all supported languages', () {
    for (final language in AppLanguage.values) {
      final strings = AppStrings(language);
      for (final text in [
        strings.storageMigrationTitle,
        strings.storageMigrationDescription,
        strings.storageMigrationKeepOpen,
        strings.storageMigrationFailure,
        strings.storageMigrationItems(1, 3),
        strings.storageMigrationFiles(1, 3, 2),
        strings.storageMigrationBytes(2048, 8192),
        ...StorageMigrationStage.values.map(
          (s) => strings.storageMigrationStage(s.name),
        ),
      ]) {
        expect(text, isNot(contains('storageMigration')));
        expect(text, isNot(contains('{')));
      }
    }
  });
}
