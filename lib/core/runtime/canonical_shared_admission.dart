// SPDX-License-Identifier: MPL-2.0
part of 'canonical_storage_migration.dart';

/// Runtime readiness belongs to the canonical migration owner. A native SH
/// lease excludes preparation/relocation while SQLite coordinates live writers.
/// This is not immutable operator attestation and grants no migration authority.
extension CanonicalSharedAdmission on CanonicalStorageMigration {
  void admitSharedComplete({
    void Function(DiagnosticCheckpoint)? onCheckpoint,
  }) {
    void step(DiagnosticCheckpoint checkpoint, void Function() action) {
      onCheckpoint?.call(checkpoint);
      void event(
        DiagnosticResult result, [
        DiagnosticReason reason = DiagnosticReason.none,
      ]) => diagnosticContext.event(
        DiagnosticEventCode.storageIntegrity,
        DiagnosticComponent.storage,
        DiagnosticStage.validation,
        result,
        checkpoint: checkpoint,
        reason: reason,
      );
      event(DiagnosticResult.start);
      try {
        action();
        onCheckpoint?.call(checkpoint);
        event(DiagnosticResult.success);
      } catch (error) {
        final classified = classifyDiagnosticError(error);
        final reason = classified == DiagnosticReason.unclassifiedError
            ? DiagnosticReason.authenticationFailure
            : classified;
        event(
          reason == DiagnosticReason.migrationDeferred ||
                  reason == DiagnosticReason.databaseBusy ||
                  reason == DiagnosticReason.databaseLocked
              ? DiagnosticResult.deferred
              : DiagnosticResult.failed,
          reason,
        );
        throw DiagnosticException(
          DiagnosticFailureDetails(
            context: diagnosticContext,
            eventCode: DiagnosticEventCode.storageIntegrity,
            stage: DiagnosticStage.validation,
            reason: reason,
          ),
        );
      }
    }

    step(
      DiagnosticCheckpoint.sharedAdmissionFiles,
      () => CanonicalDatabase.requireLiveAdmissionFiles(
        root,
        maxBytes: CanonicalStorageMigration.evidenceLimit,
      ),
    );
    Database? db;
    try {
      step(DiagnosticCheckpoint.sharedAdmissionSnapshot, () {
        db = CanonicalDatabase.openForLiveAdmission(
          root: root,
          key: key,
          maxBytes: CanonicalStorageMigration.evidenceLimit,
        );
      });
      _validateSharedJournals(db!, step);
    } finally {
      db?.close();
    }
  }

  void _validateSharedJournals(
    Database opened,
    void Function(DiagnosticCheckpoint, void Function()) step,
  ) {
    step(DiagnosticCheckpoint.attestationForeignKeys, () {
      if (opened.select('PRAGMA foreign_key_check').isNotEmpty) {
        throw CanonicalRelocationFailure(DiagnosticReason.integrityFailure);
      }
    });
    void requireComplete(bool complete) {
      if (!complete) {
        throw CanonicalRelocationFailure(DiagnosticReason.migrationDeferred);
      }
    }

    step(
      DiagnosticCheckpoint.attestationMigration,
      () => requireComplete(
        opened.select(
              'SELECT phase FROM canonical_storage_migration WHERE version=?',
              [CanonicalStorageMigration.version],
            ).singleOrNull?['phase'] ==
            'complete',
      ),
    );
    step(
      DiagnosticCheckpoint.attestationRelocation,
      () => requireComplete(
        CanonicalSharedRelocation._relocationPhase(opened) == 'complete',
      ),
    );
    step(
      DiagnosticCheckpoint.attestationGroup,
      () => requireComplete(
        opened
                .select('SELECT phase FROM group_key_promotion WHERE id=1')
                .singleOrNull?['phase'] ==
            'complete',
      ),
    );
    step(
      DiagnosticCheckpoint.attestationCleanup,
      () => requireComplete(
        !opened
            .select(
              'SELECT source,kind FROM canonical_storage_sources WHERE cleaned=0',
            )
            .any(
              (row) =>
                  row['kind'] != 'obsolete_evidence' ||
                  !_isDiagnosticLog(row['source'] as String),
            ),
      ),
    );
  }
}
