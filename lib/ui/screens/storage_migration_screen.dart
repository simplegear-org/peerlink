// SPDX-License-Identifier: MPL-2.0
import 'package:flutter/material.dart';

import '../../core/runtime/storage_migration_progress.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../localization/app_strings.dart';

/// No storage access or skip path. Bootstrap alone releases the normal shell.
class StorageMigrationScreen extends StatelessWidget {
  const StorageMigrationScreen({
    super.key,
    required this.progress,
    required this.failed,
    required this.onRetry,
    this.diagnostic,
  });

  final StorageMigrationProgress progress;
  final bool failed;
  final VoidCallback onRetry;
  final DiagnosticFailureDetails? diagnostic;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      failed ? Icons.error_outline : Icons.lock_outline,
                      size: 44,
                    ),
                    const SizedBox(height: 24),
                    Text(
                      strings.storageMigrationTitle,
                      style: Theme.of(context).textTheme.titleLarge,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      strings.storageMigrationDescription,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      strings.storageMigrationKeepOpen,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 24),
                    // Stage allocation is explicit; unknown work stays animated.
                    Row(
                      children: [
                        for (final stage in StorageMigrationStage.values.where(
                          (stage) => stage != StorageMigrationStage.complete,
                        ))
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 3,
                              ),
                              child: Tooltip(
                                message: strings.storageMigrationStage(
                                  stage.name,
                                ),
                                child: Icon(
                                  stage.index < progress.stage.index
                                      ? Icons.check_circle
                                      : stage == progress.stage
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_unchecked,
                                  color: stage.index <= progress.stage.index
                                      ? Theme.of(context).colorScheme.primary
                                      : Theme.of(context).disabledColor,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(strings.storageMigrationStage(progress.stage.name)),
                    const SizedBox(height: 12),
                    if (!failed)
                      LinearProgressIndicator(value: progress.overallFraction),
                    if (progress.overallFraction != null) ...[
                      const SizedBox(height: 8),
                      Text('${(progress.overallFraction! * 100).floor()}%'),
                    ],
                    if (progress.mediaFiles != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        strings.storageMigrationFiles(
                          progress.mediaFiles!,
                          progress.mediaTotalFiles!,
                          progress.mediaTotalFiles! - progress.mediaFiles!,
                        ),
                      ),
                      Text(
                        strings.storageMigrationBytes(
                          progress.mediaBytes!,
                          progress.mediaTotalBytes!,
                        ),
                      ),
                    ],
                    if (!failed &&
                        progress.total != null &&
                        progress.total! > 0) ...[
                      const SizedBox(height: 8),
                      Text(
                        strings.storageMigrationItems(
                          progress.completed,
                          progress.total!,
                        ),
                      ),
                    ],
                    if (failed) ...[
                      Text(
                        strings.storageMigrationFailure,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      if (diagnostic case final details?) ...[
                        SelectableText(details.supportText),
                        const SizedBox(height: 16),
                      ],
                      ElevatedButton(
                        onPressed: onRetry,
                        child: Text(strings.retry),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
