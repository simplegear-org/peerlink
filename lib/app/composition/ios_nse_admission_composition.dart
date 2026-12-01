// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import '../../core/platform/shared_storage_access.dart';
import '../../core/runtime/canonical_database.dart';
import '../../core/runtime/canonical_storage_migration.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../../core/security/shared_secret_promotion.dart';

class NseAdmissionResult {
  const NseAdmissionResult(this.reason);
  final DiagnosticReason reason;
  bool get passed => reason == DiagnosticReason.none;
}

/// Existing-ready admission. Stage 3 retains immutable EX proof; bounded
/// catch-up uses WAL-aware SH admission and borrows the handle until disposal.
/// Admission itself never migrates or creates a storage/identity/network graph.
Future<NseAdmissionResult> runNseProductionAdmission({
  required SharedStorageAccess access,
  required DiagnosticContext context,
  required void Function() check,
  required Future<void> Function(Directory) bindLog,
  required Future<void> Function(Directory) unbindLog,
  bool liveAdmission = false,
  Future<void> Function(SharedStorageHandle)? runAdmitted,
}) async {
  SharedStorageHandle? shared;
  var bound = false;
  var reason = DiagnosticReason.none;
  try {
    await context.run(
      () => context.trace(
        DiagnosticEventCode.nseAdmissionStarted,
        DiagnosticComponent.nse,
        DiagnosticStage.admission,
        () async {
          check();
          final handle = await access.acquire(requireReady: true);
          shared = handle;
          check();
          await handle.verifyProtection();
          check();
          await bindLog(handle.root);
          bound = true;
          context.event(
            DiagnosticEventCode.nseAdmissionStarted,
            DiagnosticComponent.nse,
            DiagnosticStage.admission,
            DiagnosticResult.start,
          );
          if (!handle.nativeReady) {
            throw CanonicalRelocationFailure(
              DiagnosticReason.nativeReadinessMissing,
            );
          }
          String? databaseKey;
          await context.trace(
            DiagnosticEventCode.storageKey,
            DiagnosticComponent.storage,
            DiagnosticStage.keychain,
            () async {
              for (final name in SharedSecretPromotion.profileKeys) {
                check();
                final value = await handle.secrets.read(name);
                check();
                if (value == null || value.isEmpty) {
                  throw CanonicalRelocationFailure(
                    DiagnosticReason.keychainUnavailable,
                  );
                }
                if (name == CanonicalDatabase.keyName) databaseKey = value;
              }
            },
            captureFailure: true,
          );
          final migration = CanonicalStorageMigration(
            root: handle.root,
            key: databaseKey!,
            secrets: handle.secrets,
            historicalRoots: const [],
            diagnosticContext: context,
          );
          if (liveAdmission) {
            migration.admitSharedComplete(onCheckpoint: (_) => check());
          } else {
            migration.attestSharedComplete(onCheckpoint: (_) => check());
          }
          check();
          context.event(
            DiagnosticEventCode.nseStorageReady,
            DiagnosticComponent.nse,
            DiagnosticStage.admission,
            DiagnosticResult.success,
          );
          // Optional bounded Stage 4 capability; the native lease/diagnostic
          // lifetime encloses all work and disposal. Admission-only omits it.
          await runAdmitted?.call(handle);
        },
        captureFailure: true,
      ),
    );
  } catch (error) {
    reason = classifyDiagnosticError(error);
  } finally {
    final handle = shared;
    if (handle != null) {
      try {
        await context.run(
          () => context.trace(
            DiagnosticEventCode.storageAdmission,
            DiagnosticComponent.storage,
            DiagnosticStage.cleanup,
            () async {
              try {
                if (bound) await unbindLog(handle.root);
              } finally {
                await handle.release();
              }
            },
            captureFailure: true,
          ),
        );
      } catch (error) {
        reason = classifyDiagnosticError(error);
      }
    }
  }
  return NseAdmissionResult(reason);
}
