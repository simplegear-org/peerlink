// SPDX-License-Identifier: MPL-2.0

/// Presentation contract only. The encrypted journal remains authoritative.
enum StorageMigrationStage { analysis, transfer, validation, cleanup, complete }

class StorageMigrationProgress {
  const StorageMigrationProgress(
    this.stage, {
    this.completed = 0,
    this.total,
    this.overallFraction,
    this.mediaFiles,
    this.mediaTotalFiles,
    this.mediaBytes,
    this.mediaTotalBytes,
    this.byteFraction,
  });

  final StorageMigrationStage stage;
  final int completed;
  final int? total;

  /// Explicit stage allocation, not a prediction of elapsed time.
  /// Null means that the current workload has not been measured.
  final double? overallFraction;
  final int? mediaFiles;
  final int? mediaTotalFiles;
  final int? mediaBytes;
  final int? mediaTotalBytes;

  /// Confirmed bytes within the measured media operation, never file weighting.
  final double? byteFraction;

  /// Counts cover the current bounded batch, never an invented overall percent.
  double? get fraction =>
      total == null || total == 0 ? null : (completed / total!).clamp(0.0, 1.0);
}
