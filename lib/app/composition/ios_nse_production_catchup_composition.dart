// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import '../../core/messaging/inbound_execution.dart';
import '../../core/platform/shared_storage_access.dart';
import '../../core/runtime/canonical_storage_migration.dart';
import '../../core/runtime/structured_diagnostic.dart';
import 'ios_nse_admission_composition.dart';
import 'ios_nse_relay_catchup_composition.dart';
import '../../features/chat/application/bounded_group_text_restore.dart';
import '../../features/notifications/application/notification_message_hint.dart';

/// Existing-only, authenticated SH admission encloses the common bounded
/// Reliable/Chat pipeline. Required group text has a 64 KiB ciphertext cap;
/// attachment restoration stays disabled in this production candidate.
Future<NseAdmissionResult> runNseProductionCatchup({
  required SharedStorageAccess access,
  required InboundExecution execution,
  required InboundNotificationSink notify,
  required Future<void> Function(Directory) bindLog,
  required Future<void> Function(Directory) unbindLog,
  Future<Directory> Function()? prepareMediaTemporary,
  NotificationMessageHint? notificationTarget,
  void Function(int)? onBadge,
}) async {
  if (execution.limits.maxBlobBytes != 0 &&
      execution.limits.maxBlobBytes != BoundedGroupTextRestore.maxCipherBytes) {
    execution.diagnostic.event(
      DiagnosticEventCode.nseCatchup,
      DiagnosticComponent.nse,
      DiagnosticStage.admission,
      DiagnosticResult.failed,
      reason: DiagnosticReason.invalidConfiguration,
    );
    return const NseAdmissionResult(DiagnosticReason.invalidConfiguration);
  }
  var reason = DiagnosticReason.none;
  final admission = await runNseProductionAdmission(
    access: access,
    context: execution.diagnostic,
    check: () {
      try {
        execution.check();
      } on InboundStopped catch (stopped) {
        throw CanonicalRelocationFailure(inboundStatusReason(stopped.status));
      }
    },
    bindLog: bindLog,
    unbindLog: unbindLog,
    liveAdmission: true,
    runAdmitted: (handle) async {
      final result = await IosNseRelayCatchupComposition.withSharedStorage(
        access: _AdmittedAccess(handle),
        execution: execution,
        notify: notify,
        restoreAttachments: false,
        prepareMediaTemporary: prepareMediaTemporary,
        notificationTarget: notificationTarget,
        onBadge: onBadge,
      );
      reason = inboundStatusReason(result.status);
    },
  );
  return admission.passed ? NseAdmissionResult(reason) : admission;
}

/// Borrow the already attested handle. Only the outer admission owner may
/// release its lease, after the pipeline and protected logger have closed.
class _AdmittedAccess implements SharedStorageAccess {
  const _AdmittedAccess(this.handle);
  final SharedStorageHandle handle;
  @override
  Future<SharedStorageHandle> acquire({required bool requireReady}) async {
    if (!requireReady) throw StateError('Existing admission required');
    return _BorrowedHandle(handle);
  }
}

class _BorrowedHandle implements SharedStorageHandle {
  const _BorrowedHandle(this.owner);
  final SharedStorageHandle owner;
  @override
  Directory get root => owner.root;
  @override
  bool get nativeReady => owner.nativeReady;
  @override
  get secrets => owner.secrets;
  @override
  Future<void> verifyProtection() => owner.verifyProtection();
  @override
  Future<void> release() async {}
}
