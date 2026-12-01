// SPDX-License-Identifier: MPL-2.0
part of 'canonical_storage_migration.dart';

extension CanonicalArchiveCleanup on CanonicalStorageMigration {
  /// Explicit operator recovery only. The domain proof must re-read the durable
  /// destination and account for ALL archive data before any source is removed.
  /// This never runs in normal startup or widens relocation's file allowlist.
  Future<void> retireAuditedRecoveryArchives({
    required List<String> relativePaths,
    required Future<void> Function() verifyRecoveredData,
  }) => ApplicationPersistence.withMutationLock('canonical_storage_v2', () async {
    requireComplete();
    final frozen = <String, String>{};
    for (final path in relativePaths) {
      if (!RegExp(r'^database/recovery/source-\d+\.sqlite$').hasMatch(path) &&
          path != 'database/rollback-recovery-v1/files.sqlite') {
        throw CanonicalRelocationFailure(DiagnosticReason.foreignStorageFile);
      }
      final file = File('${root.path}/$path');
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.resolveSymbolicLinks() != file.absolute.path) {
        throw CanonicalRelocationFailure(DiagnosticReason.invalidCanonicalRoot);
      }
      CanonicalDatabase.requireNoAttestationSidecars(file);
      frozen[path] = await CanonicalSharedRelocation._relocationDigest(file);
    }
    await verifyRecoveredData();
    final db = _open();
    try {
      db.execute('PRAGMA synchronous=FULL');
      final context = diagnosticContext.withStorageJournal(db);
      await context.run(
        () => context.trace(
          DiagnosticEventCode.migrationRecovery,
          DiagnosticComponent.storage,
          DiagnosticStage.cleanup,
          () async {
            db.execute(
              'CREATE TABLE IF NOT EXISTS canonical_archive_cleanup '
              '(source TEXT PRIMARY KEY,digest TEXT NOT NULL,phase TEXT NOT NULL)',
            );
            for (final entry in frozen.entries) {
              final file = File('${root.path}/${entry.key}');
              if (await CanonicalSharedRelocation._relocationDigest(file) !=
                  entry.value) {
                throw CanonicalRelocationFailure(
                  DiagnosticReason.integrityMismatch,
                );
              }
            }
            // Durable proof precedes unlink. A failed unlink keeps a pending row;
            // it never publishes native/shared readiness or deletes other files.
            for (final entry in frozen.entries) {
              db.execute(
                'INSERT INTO canonical_archive_cleanup VALUES(?,?,?) '
                'ON CONFLICT(source) DO UPDATE SET digest=excluded.digest,phase=excluded.phase',
                [entry.key, entry.value, 'verified'],
              );
            }
            CanonicalSharedRelocation._checkpointRelocationDatabase(db);
            for (final entry in frozen.entries) {
              final file = File('${root.path}/${entry.key}');
              if (await CanonicalSharedRelocation._relocationDigest(file) !=
                  entry.value) {
                throw CanonicalRelocationFailure(
                  DiagnosticReason.integrityMismatch,
                );
              }
              await file.delete();
              db.execute(
                "UPDATE canonical_archive_cleanup SET phase='deleted' WHERE source=?",
                [entry.key],
              );
              CanonicalSharedRelocation._checkpointRelocationDatabase(db);
            }
          },
          captureFailure: true,
        ),
      );
    } finally {
      db.close();
    }
  });
}
