// SPDX-License-Identifier: MPL-2.0
import 'package:flutter/widgets.dart';

import '../../core/runtime/storage_migration_progress.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../screens/storage_migration_screen.dart';

/// The ready builder is lazy: no Chat/Calls graph is built behind migration.
class StorageStartupGate extends StatelessWidget {
  const StorageStartupGate({
    super.key,
    required this.progress,
    required this.failed,
    required this.ready,
    required this.onRetry,
    required this.readyBuilder,
    required this.waitingBuilder,
    this.diagnostic,
  });

  final StorageMigrationProgress? progress;
  final bool failed;
  final bool ready;
  final VoidCallback onRetry;
  final WidgetBuilder readyBuilder;
  final WidgetBuilder waitingBuilder;
  final DiagnosticFailureDetails? diagnostic;

  @override
  Widget build(BuildContext context) {
    final current = progress;
    if (failed ||
        current != null && current.stage != StorageMigrationStage.complete) {
      return StorageMigrationScreen(
        progress:
            current ??
            const StorageMigrationProgress(StorageMigrationStage.analysis),
        failed: failed,
        onRetry: onRetry,
        diagnostic: diagnostic,
      );
    }
    if (ready && !failed) return readyBuilder(context);
    return waitingBuilder(context);
  }
}
