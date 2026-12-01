// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate' show RemoteError, IsolateSpawnException;
import 'dart:math';

import 'package:sqlite3/sqlite3.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'diagnostic_privacy.dart';

enum DiagnosticLevel { debug, info, warn, error }

enum DiagnosticComponent {
  runtime,
  chat,
  media,
  relay,
  storage,
  nse,
  calls,
  push,
}

enum DiagnosticStage {
  transport,
  operation,
  admission,
  persist,
  read,
  encrypt,
  dispatch,
  upload,
  download,
  validation,
  decrypt,
  chatCommit,
  ledgerCommit,
  ack,
  notification,
  completion,
  signaling,
  ice,
  media,
  root,
  keychain,
  integrity,
  checkpoint,
  cleanup,
  recovery,
}

enum DiagnosticResult { start, success, failed, deferred, cancelled }

enum DiagnosticProcessRole { runner, nse, androidWorker }

enum DiagnosticFailureKind {
  stateError,
  formatError,
  argumentError,
  rangeError,
  fileSystemError,
  sqliteError,
  platformError,
  timeout,
  typeError,
  missingMethod,
  workerError,
  unsupported,
  authentication,
  other,
}

DiagnosticFailureKind diagnosticFailureKind(Object error) {
  if (error is DiagnosticOperationFailure &&
      error.diagnosticDetails?.failureKind != null) {
    return error.diagnosticDetails!.failureKind!;
  }
  if (error is TimeoutException) return DiagnosticFailureKind.timeout;
  if (error is FileSystemException) {
    return DiagnosticFailureKind.fileSystemError;
  }
  if (error is SqliteException) return DiagnosticFailureKind.sqliteError;
  if (error is PlatformException) return DiagnosticFailureKind.platformError;
  if (error is FormatException) return DiagnosticFailureKind.formatError;
  if (error is RangeError) return DiagnosticFailureKind.rangeError;
  if (error is ArgumentError) return DiagnosticFailureKind.argumentError;
  if (error is TypeError) return DiagnosticFailureKind.typeError;
  if (error is NoSuchMethodError) return DiagnosticFailureKind.missingMethod;
  if (error is RemoteError || error is IsolateSpawnException) {
    return DiagnosticFailureKind.workerError;
  }
  if (error is UnsupportedError) return DiagnosticFailureKind.unsupported;
  if (error is SecretBoxAuthenticationError) {
    return DiagnosticFailureKind.authentication;
  }
  if (error is StateError) return DiagnosticFailureKind.stateError;
  return DiagnosticFailureKind.other;
}

enum DiagnosticEventCode {
  runtimeFailure,
  relayTransport,
  chatSend,
  pendingCommit,
  messageEncrypt,
  relayDispatch,
  mediaSend,
  mediaPrepare,
  mediaImport,
  mediaEncrypt,
  relayUpload,
  mediaDownload,
  messageReferenceCommit,
  relayAttempt,
  relayFetch,
  envelopeValidation,
  messageDecrypt,
  chatDurableCommit,
  chatInboundAdmission,
  chatInboundDispatch,
  chatInboundFinalize,
  chatSummaryReconcile,
  chatNotificationDispatch,
  ledgerCommit,
  relayAck,
  nseCatchup,
  nseRun,
  storageAdmission,
  storageSuspendAudit,
  storageStateSuspendAudit,
  storageChatSuspendAudit,
  storageChatQuiesce,
  storageExecutionLease,
  relayPollLifecycle,
  backgroundSync,
  notificationPresentation,
  inboundDiagnostic,
  inboundBatch,
  loggerHealth,
  reliableRetry,
  nativeCallback,
  callkitReport,
  nseReceived,
  nseNotificationHint,
  nseAdmissionStarted,
  nseStorageReady,
  nseRuntimeStarted,
  nseRelayStarted,
  nseRelayCompleted,
  nseContentPrepared,
  nseBadgeSnapshot,
  nseBadgeApplied,
  nseCompleted,
  nseExpired,
  nseFallback,
  callStarted,
  callSignalingStarted,
  callSignalingCompleted,
  callRemoteResponse,
  callIceChecking,
  callIceConnected,
  callMediaStarted,
  callEnded,
  callFailed,
  callRecovery,
  callNotificationDecline,
  callNotificationPresentation,
  callAudioRoute,
  callMediaInitialization,
  callCamera,
  callTeardown,
  turnSelection,
  storageOpen,
  storageIntegrity,
  storageRoot,
  storageKey,
  storageTransaction,
  migrationStarted,
  migrationCheckpoint,
  migrationRecovery,
  migrationCompleted,
  relocationStarted,
  relocationCheckpoint,
  relocationCompleted,
  pushHttpResponse,
  pushHealthProbe,
  serverHealthRefresh,
  groupKeyRecovery,
  groupControlWake,
  groupMembershipChange,
}

enum DiagnosticReason {
  transportUnavailable,
  none,
  unclassifiedError,
  networkTimeout,
  socketFailure,
  tlsFailure,
  httpFailure,
  relayUnavailable,
  quorumNotReached,
  sessionKeyUnavailable,
  groupKeyUnavailable,
  groupRecoveryInFlight,
  groupRecoveryCooldown,
  groupRecoveryBudgetExhausted,
  backgroundExecutionDeadline,
  backgroundNativeExpiration,
  controlWakeInFlight,
  controlWakeCooldown,
  boundedStateLimitExceeded,
  encryptionFailed,
  authenticationFailure,
  integrityMismatch,
  storageUnavailable,
  storageFull,
  permissionDenied,
  foreignStorageFile,
  recoveryEvidenceUnaccounted,
  recoveryMediaUnavailable,
  recoverySecretUnaccounted,
  databaseBusy,
  databaseLocked,
  databaseFailure,
  keychainUnavailable,
  leaseUnavailable,
  storageExecutionExpired,
  invalidEnvelope,
  cancelled,
  deferred,
  decryptDeferred,
  mediaDeferred,
  nseExpiration,
  retryRequired,
  inboundDispatchUnsupported,
  inboundHandlerUnavailable,
  groupRecoveryUnknownGroup,
  groupRecoveryNoResponder,
  groupKeyAlreadyCurrent,
  groupKeyHistoricalRetained,
  groupKeyHistoricalImported,
  groupKeyAckUnmatched,
  groupKeyAckDeferred,
  groupKeyTransportExpired,
  relayKeyRetentionUnverified,
  groupKeyVersionConflict,
  groupAdminDelegationRejected,
  groupKeyCurrentChanged,
  relayTargetScanNoProgress,
  relayTargetScanLimit,
  groupKeySenderNotMember,
  groupSenderNotMember,
  groupRecipientNotMember,
  groupKeySenderNotModerator,
  groupKeyOwnerMissing,
  groupKeyOwnerMismatch,
  groupKeyRepairMembershipChanged,
  groupKeyRepairInFlight,
  groupKeyRepairCooldown,
  groupKeyRepairVersionJump,
  inboundScopeMismatch,
  inboundDispatchIgnored,
  inboundGroupKeyRequestDeferred,
  inboundGroupKeyAckDeferred,
  inboundGroupMembershipDenied,
  inboundTextReserved,
  notificationTargetUnavailable,
  invalidConfiguration,
  notFound,
  emptyResult,
  writeFailure,
  queueFull,
  databaseUnavailable,
  storageCorruption,
  invalidCanonicalRoot,
  rootRelativePath,
  rootSymlinkEscape,
  rootTypeInvalid,
  rootMissing,
  nativeReplyInvalid,
  nativeReadinessMissing,
  canonicalEvidenceMissing,
  canonicalStateInconsistent,
  canonicalRootsConflicting,
  legacyRootsAmbiguous,
  legacySchemaUnsupported,
  legacyDataUnmigrated,
  migrationSourceUnvalidated,
  mediaSourcesAmbiguous,
  mediaArchived,
  migrationRecordSkipped,
  mediaReferenceUnresolved,
  mediaInventoryChanged,
  mediaSourceChanged,
  mediaSourceUnsafe,
  integrityFailure,
  migrationDeferred,
  protectedStateDenied,
  appGroupUnavailable,
  protectionAttributeMissing,
  protectionClassMismatch,
  protectionAttributeInvalid,
  protectionSimulated,
  keychainEntitlementMissing,
  keychainAccessDenied,
  iceConnectionFailed,
  iceDisconnected,
  signalingUnavailable,
  signalingTimeout,
  turnUnavailable,
  remoteRejected,
  remoteCancelled,
  writerLeaseInFlight,
  duplicateCall,
  blockedCaller,
  callPresentationInApp,
  callPresentationSystem,
  callkitFocusFilter,
  localCancelled,
  localRejected,
  mediaInitializationFailed,
  nativeRuntimeUnavailable,
  nativeBridgeTimeout,
  nativeWorkloadFailed,
  pluginUnavailable,
  audioRouteUnavailable,
  cameraUnavailable,
  teardownFailed,
}

enum DiagnosticSizeRange { under1MiB, under16MiB, under64MiB, atLeast64MiB }

enum DiagnosticAttachment { image, video, audio, file }

String _wire(Enum value) => value.name.replaceAllMapped(
  RegExp('[A-Z]'),
  (m) => '_${m[0]!.toLowerCase()}',
);

/// Never consult toString(), runtimeType, SQL text or arbitrary exception fields.
abstract interface class DiagnosticFailure {
  DiagnosticReason get diagnosticReason;
}

/// Safe support data only: enums and logger-generated correlation, never errors.
final class DiagnosticFailureDetails {
  DiagnosticFailureDetails({
    required DiagnosticContext context,
    required this.eventCode,
    required this.stage,
    required this.reason,
    this.checkpoint,
    this.failureKind,
  }) : operationId = context.operationId,
       processRole = context.processRole,
       runId = context.runId;

  final String operationId;
  final String runId;
  final DiagnosticProcessRole processRole;
  final DiagnosticEventCode eventCode;
  final DiagnosticStage stage;
  final DiagnosticReason reason;
  final DiagnosticCheckpoint? checkpoint;
  final DiagnosticFailureKind? failureKind;
  DiagnosticResult get result => DiagnosticResult.failed;

  String get supportText =>
      'event_code: ${_wire(eventCode).toUpperCase()}\n'
      'stage: ${_wire(stage)}\n'
      'reason_code: ${_wire(reason)}\n'
      '${checkpoint == null ? '' : 'checkpoint: ${_wire(checkpoint!)}\n'}'
      '${failureKind == null ? '' : 'failure_kind: ${_wire(failureKind!)}\n'}'
      'result: ${_wire(result)}\n'
      'process_role: ${_wire(processRole)}\n'
      'operation_id: $operationId\n'
      'run_id: $runId';
}

abstract interface class DiagnosticOperationFailure
    implements DiagnosticFailure {
  DiagnosticFailureDetails? get diagnosticDetails;
}

/// Opt-in boundary wrapper. Original exceptions/paths/SQL are not retained.
final class DiagnosticException extends StateError
    implements DiagnosticOperationFailure {
  DiagnosticException(this.diagnosticDetails) : super('Operation unavailable');
  @override
  final DiagnosticFailureDetails diagnosticDetails;
  @override
  DiagnosticReason get diagnosticReason => diagnosticDetails.reason;
}

DiagnosticReason classifyDiagnosticError(Object error) {
  if (error is DiagnosticFailure) return error.diagnosticReason;
  if (error is MissingPluginException) {
    return DiagnosticReason.pluginUnavailable;
  }
  if (error is PlatformException) {
    // Only fixed producer codes and numeric OSStatus are admitted. Never copy
    // the platform message/details into the support envelope.
    if (error.code == 'Unexpected security result code') {
      return switch (error.details) {
        -34018 => DiagnosticReason.keychainEntitlementMissing,
        -25308 => DiagnosticReason.protectedStateDenied,
        -25293 => DiagnosticReason.keychainAccessDenied,
        _ => DiagnosticReason.keychainUnavailable,
      };
    }
    return switch (error.code) {
      'storage_unavailable' => DiagnosticReason.storageUnavailable,
      'native_storage_unavailable' => DiagnosticReason.storageUnavailable,
      'call_action_ack_failed' ||
      'call_action_release_failed' ||
      'call_action_failed' => DiagnosticReason.storageUnavailable,
      'invalid_message_notification' => DiagnosticReason.invalidConfiguration,
      'storage_protection_invalid_root' =>
        DiagnosticReason.invalidCanonicalRoot,
      'storage_protection_root_missing' => DiagnosticReason.rootMissing,
      'storage_protection_limit' => DiagnosticReason.boundedStateLimitExceeded,
      'storage_protection_class_mismatch' =>
        DiagnosticReason.protectionClassMismatch,
      'storage_protection_full' => DiagnosticReason.storageFull,
      'storage_protection_permission_denied' =>
        DiagnosticReason.permissionDenied,
      'INCORRECT_MAC' => DiagnosticReason.authenticationFailure,
      'UNSUPPORTED_ALGORITHM' => DiagnosticReason.encryptionFailed,
      'CAUGHT_ERROR' => DiagnosticReason.nativeWorkloadFailed,
      _ => DiagnosticReason.unclassifiedError,
    };
  }
  if (error is TimeoutException) return DiagnosticReason.networkTimeout;
  if (error is SocketException) return DiagnosticReason.socketFailure;
  if (error is HttpException) return DiagnosticReason.httpFailure;
  if (error is FileSystemException) {
    return switch (error.osError?.errorCode) {
      2 => DiagnosticReason.notFound,
      28 || 112 => DiagnosticReason.storageFull,
      1 || 13 => DiagnosticReason.permissionDenied,
      _ => DiagnosticReason.storageUnavailable,
    };
  }
  if (error is SqliteException) {
    return switch (error.resultCode & 0xff) {
      5 => DiagnosticReason.databaseBusy,
      6 => DiagnosticReason.databaseLocked,
      11 => DiagnosticReason.storageCorruption,
      13 => DiagnosticReason.storageFull,
      _ => DiagnosticReason.databaseFailure,
    };
  }
  if (error is FormatException) return DiagnosticReason.invalidEnvelope;
  if (error is SecretBoxAuthenticationError) {
    return DiagnosticReason.authenticationFailure;
  }
  if (error is StateError) {
    return switch (error.message) {
      'Call decline relay delivery unavailable' =>
        DiagnosticReason.relayUnavailable,
      'Call decline runtime unavailable' => DiagnosticReason.leaseUnavailable,
      'Invalid shared storage capability' =>
        DiagnosticReason.invalidConfiguration,
      'Shared storage capability unavailable' =>
        DiagnosticReason.invalidCanonicalRoot,
      'Shared storage bridge unavailable' =>
        DiagnosticReason.nativeRuntimeUnavailable,
      'Shared storage lease released' => DiagnosticReason.leaseUnavailable,
      'Inconsistent canonical storage state' =>
        DiagnosticReason.canonicalStateInconsistent,
      'Canonical key exists without storage evidence' =>
        DiagnosticReason.canonicalEvidenceMissing,
      'Conflicting canonical roots' =>
        DiagnosticReason.canonicalRootsConflicting,
      'Ambiguous legacy storage roots' => DiagnosticReason.legacyRootsAmbiguous,
      'Unsupported migration source table' =>
        DiagnosticReason.legacySchemaUnsupported,
      'Legacy history migration is incomplete' ||
      'Historical database has unmigrated tables' ||
      'Historical state has unmigrated records' =>
        DiagnosticReason.legacyDataUnmigrated,
      'Unvalidated legacy source blocks cleanup' ||
      'Active application source was not validated' ||
      'Unvalidated database snapshot blocks cleanup' =>
        DiagnosticReason.migrationSourceUnvalidated,
      'Ambiguous picker sources block canonical cleanup' =>
        DiagnosticReason.mediaSourcesAmbiguous,
      'Unowned legacy media requires reference recovery' ||
      'Unowned historical picker requires reference recovery' ||
      'Historical media requires reference recovery' ||
      'Legacy media has no durable consumer' ||
      'Legacy media still has source consumers' =>
        DiagnosticReason.mediaReferenceUnresolved,
      'Frozen legacy media inventory changed' ||
      'Frozen legacy media source is missing' =>
        DiagnosticReason.mediaInventoryChanged,
      'Legacy media changed since frozen inventory' ||
      'Legacy media changed after promotion' ||
      'Media source changed during import' =>
        DiagnosticReason.mediaSourceChanged,
      'Ambiguous legacy media link' ||
      'Legacy media source changed type' ||
      'Legacy media cleanup parent changed' ||
      'Legacy media ownership is unproven' =>
        DiagnosticReason.mediaSourceUnsafe,
      'Ambiguous historical media content' =>
        DiagnosticReason.mediaSourcesAmbiguous,
      'Media migration validation failed' ||
      'Media index validation failed' ||
      'Canonical media validation failed' ||
      'Canonical media reference validation failed' =>
        DiagnosticReason.integrityMismatch,
      'Media migration object is missing' => DiagnosticReason.notFound,
      'Storage inventory limit exceeded' ||
      'Storage recovery evidence limit exceeded' ||
      'Media inventory limit exceeded' ||
      'Picker inventory limit exceeded' =>
        DiagnosticReason.boundedStateLimitExceeded,
      'Required canonical migration journal is missing' ||
      'Invalid canonical migration phase' =>
        DiagnosticReason.canonicalStateInconsistent,
      'Storage source changed during inventory' ||
      'Canonical cleanup integrity validation failed' =>
        DiagnosticReason.integrityFailure,
      'Private migration requires explicit recovery' =>
        DiagnosticReason.migrationDeferred,
      'Conflicting protected items' ||
      'Unowned shared protected item' ||
      'Shared protected item verification failed' ||
      'Required protected item unavailable' ||
      'Existing shared profile unavailable' =>
        DiagnosticReason.keychainUnavailable,
      'TURN is not available' => DiagnosticReason.turnUnavailable,
      'Invalid shared relocation roots' ||
      'Unsafe shared storage entry' => DiagnosticReason.invalidCanonicalRoot,
      'Canonical database key is unavailable' ||
      'Canonical database key unavailable' ||
      'Canonical media key unavailable' ||
      'Invalid media key' ||
      'Canonical database key validation failed' =>
        DiagnosticReason.keychainUnavailable,
      'Canonical database could not be unlocked' ||
      'Encrypted SQLite provider is unavailable' ||
      'Shared canonical database unavailable' =>
        DiagnosticReason.databaseUnavailable,
      'Shared database authentication failed' ||
      'Canonical database integrity validation failed' ||
      'Canonical storage integrity validation failed' ||
      'Database recovery validation failed' ||
      'Legacy database integrity validation failed' =>
        DiagnosticReason.integrityFailure,
      'Canonical database schema is busy' ||
      'Canonical writer is active' ||
      'Legacy database checkpoint is busy' => DiagnosticReason.databaseBusy,
      'Canonical storage requires foreground migration' ||
      'Canonical storage requires foreground readiness' ||
      'Canonical database requires foreground completion' =>
        DiagnosticReason.migrationDeferred,
      'Canonical attestation requires quiescence' =>
        DiagnosticReason.migrationDeferred,
      'Canonical media requires foreground migration' =>
        DiagnosticReason.migrationDeferred,
      'Media content integrity conflict' ||
      'Encrypted media validation failed' => DiagnosticReason.integrityMismatch,
      'Media storage not ready' ||
      'Media store closed' ||
      'Outbound media source unavailable' =>
        DiagnosticReason.storageUnavailable,
      'Application mutation lease is unavailable' =>
        DiagnosticReason.leaseUnavailable,
      'Group historical key unavailable' =>
        DiagnosticReason.groupKeyUnavailable,
      'Group metadata exceeds bounded admission' =>
        DiagnosticReason.boundedStateLimitExceeded,
      'Group decryption candidates exceed bound' =>
        DiagnosticReason.boundedStateLimitExceeded,
      'Application state exceeds bounded admission' =>
        DiagnosticReason.boundedStateLimitExceeded,
      'Invalid badge range' => DiagnosticReason.invalidConfiguration,
      'Invalid bounded calls history' ||
      'Invalid calls entry' ||
      'Invalid calls seen state' => DiagnosticReason.integrityFailure,
      'Canonical application state is unavailable' =>
        DiagnosticReason.storageUnavailable,
      'Diagnostic export limit exceeded' =>
        DiagnosticReason.boundedStateLimitExceeded,
      'Group state requires foreground recovery' =>
        DiagnosticReason.migrationDeferred,
      'Only group owner or administrator can manage participants' ||
      'Missing group administrator delegation' =>
        DiagnosticReason.permissionDenied,
      'Conflicting group key version' =>
        DiagnosticReason.groupKeyVersionConflict,
      'Group key authority unavailable' =>
        DiagnosticReason.groupRecoveryUnknownGroup,
      _ => DiagnosticReason.unclassifiedError,
    };
  }
  return DiagnosticReason.unclassifiedError;
}

/// Tokens are generated locally or admitted through a trusted native envelope.
/// Push payloads and domain identifiers must never be passed to that adapter.
final class DiagnosticContext {
  DiagnosticContext._(
    this.logger,
    this.operationId,
    this.parentOperationId,
    this.processRole,
    this.runId,
  );
  static const _zoneKey = #peerlinkDiagnosticContext;
  static DiagnosticContext? get current =>
      Zone.current[_zoneKey] as DiagnosticContext?;
  final DiagnosticLogger logger;
  final String operationId;
  final String? parentOperationId;
  final DiagnosticProcessRole processRole;
  final String runId;
  DiagnosticContext forProcess(DiagnosticProcessRole role) =>
      DiagnosticContext._(logger, operationId, parentOperationId, role, runId);
  DiagnosticContext child() => logger.context(parent: this);
  DiagnosticContext rootOperation() => DiagnosticContext._(
    logger,
    DiagnosticLogger._token(),
    null,
    processRole,
    runId,
  );

  /// Only the authenticated canonical SQLCipher owner calls this while holding
  /// its writer lease. A random migration correlation survives process death;
  /// run_id continues to identify the current process. No domain ID is accepted.
  DiagnosticContext withStorageJournal(
    Database database, {
    bool relocation = false,
  }) {
    database.execute(
      'CREATE TABLE IF NOT EXISTS canonical_storage_operation '
      '(owner TEXT PRIMARY KEY, operation_id TEXT NOT NULL)',
    );
    database.execute(
      'INSERT OR IGNORE INTO canonical_storage_operation VALUES(?,?)',
      [relocation ? 'relocation' : 'migration', operationId],
    );
    final token = database.select(
      'SELECT operation_id FROM canonical_storage_operation WHERE owner=?',
      [relocation ? 'relocation' : 'migration'],
    ).single['operation_id'];
    if (token is! String || !RegExp(r'^[0-9a-f]{32}$').hasMatch(token)) {
      throw StateError('Invalid storage diagnostic journal');
    }
    return DiagnosticContext._(
      logger,
      token,
      parentOperationId,
      processRole,
      runId,
    );
  }

  T run<T>(T Function() operation) =>
      runZoned(operation, zoneValues: {_zoneKey: this});

  /// Dart error-boundary evidence; native process termination requires an OS report.
  void reportUnhandledFailure(Object error, DiagnosticCheckpoint checkpoint) =>
      event(
        DiagnosticEventCode.runtimeFailure,
        DiagnosticComponent.runtime,
        DiagnosticStage.operation,
        DiagnosticResult.failed,
        reason: classifyDiagnosticError(error),
        checkpoint: checkpoint,
        failureKind: diagnosticFailureKind(error),
      );

  void event(
    DiagnosticEventCode code,
    DiagnosticComponent component,
    DiagnosticStage stage,
    DiagnosticResult result, {
    DiagnosticReason reason = DiagnosticReason.none,
    DiagnosticLevel? level,
    Duration? elapsed,
    int? attempt,
    bool? retryable,
    int? endpointSlot,
    int? candidates,
    int? httpStatus,
    DiagnosticSizeRange? sizeRange,
    DiagnosticAttachment? attachment,
    DiagnosticCheckpoint? checkpoint,
    DiagnosticFailureKind? failureKind,
    int? count,
  }) => logger.event(
    this,
    code,
    component,
    stage,
    result,
    reason: reason,
    level: level,
    elapsed: elapsed,
    attempt: attempt,
    retryable: retryable,
    endpointSlot: endpointSlot,
    candidates: candidates,
    httpStatus: httpStatus,
    sizeRange: sizeRange,
    attachment: attachment,
    checkpoint: checkpoint,
    failureKind: failureKind,
    count: count,
  );

  /// The context is immutable; async callbacks inherit it without a global
  /// mutable current operation. Explicit contexts can cross admission boundaries.
  Future<T> trace<T>(
    DiagnosticEventCode code,
    DiagnosticComponent component,
    DiagnosticStage stage,
    FutureOr<T> Function() operation, {
    DiagnosticReason Function(Object)? classify,
    DiagnosticResult Function(T)? outcome,
    DiagnosticReason Function(T)? reason,
    int? attempt,
    DiagnosticSizeRange? sizeRange,
    DiagnosticAttachment? attachment,
    bool captureFailure = false,
    DiagnosticCheckpoint? checkpoint,
  }) => run(() async {
    final watch = Stopwatch()..start();
    event(
      code,
      component,
      stage,
      DiagnosticResult.start,
      attempt: attempt,
      sizeRange: sizeRange,
      attachment: attachment,
      checkpoint: checkpoint,
    );
    try {
      final value = await operation();
      event(
        code,
        component,
        stage,
        outcome?.call(value) ?? DiagnosticResult.success,
        reason: reason?.call(value) ?? DiagnosticReason.none,
        elapsed: watch.elapsed,
        attempt: attempt,
        sizeRange: sizeRange,
        attachment: attachment,
        checkpoint: checkpoint,
      );
      return value;
    } catch (error) {
      final reason = classify?.call(error) ?? classifyDiagnosticError(error);
      event(
        code,
        component,
        stage,
        switch (reason) {
          DiagnosticReason.cancelled => DiagnosticResult.cancelled,
          DiagnosticReason.groupKeyUnavailable ||
          DiagnosticReason.groupKeyRepairCooldown ||
          DiagnosticReason.groupKeyRepairInFlight ||
          DiagnosticReason.sessionKeyUnavailable ||
          DiagnosticReason.decryptDeferred ||
          DiagnosticReason.mediaDeferred ||
          DiagnosticReason.leaseUnavailable ||
          DiagnosticReason.nseExpiration ||
          DiagnosticReason.backgroundExecutionDeadline ||
          DiagnosticReason.backgroundNativeExpiration ||
          DiagnosticReason.retryRequired => DiagnosticResult.deferred,
          DiagnosticReason.migrationDeferred => DiagnosticResult.deferred,
          _ => DiagnosticResult.failed,
        },
        reason: reason,
        elapsed: watch.elapsed,
        attempt: attempt,
        sizeRange: sizeRange,
        attachment: attachment,
        checkpoint: checkpoint,
        failureKind: captureFailure ? diagnosticFailureKind(error) : null,
      );
      if (captureFailure &&
          !(error is DiagnosticOperationFailure &&
              error.diagnosticDetails != null)) {
        throw DiagnosticException(
          DiagnosticFailureDetails(
            context: this,
            eventCode: code,
            stage: stage,
            reason: reason,
            checkpoint: checkpoint,
            failureKind: diagnosticFailureKind(error),
          ),
        );
      }
      rethrow;
    }
  });
}

typedef DiagnosticSink = void Function(String encoded);

/// Codes describe observations; only *Durable entries attest journal commits.
enum DiagnosticCheckpoint {
  androidCallWindowPresent,
  androidCallWindowClose,
  flutterError,
  platformError,
  zoneError,
  relayPollBackoff,
  relayHealthProbe,
  bootstrapHealthProbe,
  turnHealthProbe,
  pushHealthRefresh,
  relayCooldownCleared,
  relayHttpRequest,
  pushHealthConnect,
  pushHealthResponseHeaders,
  pushHealthResponseBody,
  storageDatabasePrepare,
  storageInventory,
  storageSourceValidation,
  storageChatOpen,
  storageApplicationOpen,
  storageSecrets,
  storageLegacyLoad,
  storageLegacyImport,
  storageLedgerImport,
  storageMaintenance,
  storageMediaOpen,
  storageMediaValidation,
  storagePromotion,
  storageMediaCleanup,
  storageLegacyCleanup,
  storageGroupKeys,
  storageReadiness,
  storagePreparationCleanup,
  badgeUnread,
  badgeMissed,
  badgeSnapshot,
  badgeStartup,
  badgeBridge,
  chatOpenHistoryReconcile,
  groupKeyRequest,
  groupKeyResponse,
  groupKeySenderSync,
  groupKeyRepair,
  relayNotificationTargetScan,
  groupDelegationRequest,
  groupParticipantAdd,
  groupParticipantRemove,
  groupMembersWake,
  groupInviteWake,
  legacyShared,
  releasePreparation,
  privateCanonical,
  sharedCanonical,
  partialMigration,
  partialRelocation,
  freshShared,
  inventoryDurable,
  stagingDurable,
  promotedDurable,
  cleanupDurable,
  completeDurable,
  sourceSealed,
  databaseCopied,
  mediaCopied,
  destinationVerified,
  rootPromoted,
  beforeCleanup,
  sourceFileRemoved,
  sourceRemoved,
  sharedReady,
  attestationSidecars,
  sharedAdmissionFiles,
  sharedAdmissionSnapshot,
  attestationIntegrity,
  attestationForeignKeys,
  attestationMigration,
  attestationRelocation,
  attestationGroup,
  attestationCleanup,
  chatPolicy,
  notificationTargetRead,
  notificationTargetLedger,
  notificationTargetMessage,
  notificationTargetDeletedGroup,
  notificationTargetIdentity,
  notificationTargetRecipient,
  notificationTargetScope,
  notificationTargetSender,
  notificationTargetDirection,
  notificationTargetUnread,
  notificationTargetMembership,
  notificationTargetAccess,
  notificationTargetMute,
  notificationTargetPresentation,
  notificationTargetTitle,
  chatDirectScope,
  chatGroupScope,
  chatGroupMembership,
  chatReservedText,
  chatControlDelete,
  chatControlProfileAvatar,
  chatControlProfileAvatarRemove,
  chatControlProfileAvatarQuery,
  chatControlProfileUsername,
  chatControlGroupInvite,
  chatControlGroupKeyRequest,
  chatControlGroupKeyAck,
  chatControlGroupDelete,
  chatControlGroupChatDelete,
  chatControlGroupMembers,
  chatControlAccountPairRequest,
  chatControlAccountPairApproval,
  chatControlAccountPairRejection,
  chatControlAccountMembership,
  chatControlIgnored,
  chatLocalState,
  chatGroupKey,
  groupTextBlob,
  groupTextBudget,
  groupTextDeadline,
  mediaBootstrapKey,
  groupTextDecrypt,
  groupKeyCandidates,
  groupKeyControl,
  groupKeyEpochGrant,
  groupKeyHistoricalRead,
  groupKeyAckObligation,
  groupKeyAckEnqueue,
  groupKeyDeliveryProjection,
  groupKeyAckValidation,
  groupKeyDeliveryRetry,
  groupKeyRecipientRevoked,
  groupKeyOutgoingAdmission,
  groupKeyRelayRetention,
  foregroundDelivery,
  inboundEnvelopeDeferred,
  mediaBootstrapKeyWrite,
  mediaLegacyMigration,
  mediaEmbeddedAvatars,
  mediaEmbeddedMessages,
  mediaPickerMigration,
  mediaReferences,
  mediaBootstrapSchema,
  mediaTemporaryProtection,
  mediaTemporaryRuntime,
  nseTemporaryPathShape,
  nseTemporaryEntryType,
  nseTemporaryCanonicalPath,
  diagnosticExport,
}

/// One finite schema shared by console and file adapters. Sinks see identical
/// serialized records, never exceptions or untrusted producer strings.
final class DiagnosticLogger {
  DiagnosticLogger({
    required DiagnosticSink console,
    required DiagnosticSink file,
    required bool Function(DiagnosticLevel level) enabled,
    this.processRole = DiagnosticProcessRole.runner,
  }) : _console = console,
       _file = file,
       _enabled = enabled,
       runId = _token();
  final DiagnosticSink _console;
  final DiagnosticSink _file;
  final bool Function(DiagnosticLevel) _enabled;
  final DiagnosticProcessRole processRole;
  final String runId;
  bool _emitting = false;
  static String _token() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  DiagnosticContext context({DiagnosticContext? parent}) => DiagnosticContext._(
    this,
    _token(),
    parent?.operationId,
    parent?.processRole ?? processRole,
    parent?.runId ?? runId,
  );

  /// Only the trusted native adapter supplies this closed, bounded envelope.
  /// Never ingest APNs/FCM payloads or arbitrary producer dictionaries here.
  DiagnosticContext? nativeContext(Object? value) {
    if (value is! Map || value.length != 3) return null;
    final operation = value['operation_id'];
    final run = value['run_id'];
    final role = value['process_role'];
    final token = RegExp(r'^[0-9a-f]{32}$');
    if (operation is! String ||
        run is! String ||
        !token.hasMatch(operation) ||
        !token.hasMatch(run)) {
      return null;
    }
    final parsed = DiagnosticProcessRole.values
        .where((v) => _wire(v) == role)
        .firstOrNull;
    if (parsed == null) return null;
    return DiagnosticContext._(this, operation, null, parsed, run);
  }

  /// Re-encode finite native fields, never forward a native string to a sink.
  bool nativeEvent(DiagnosticContext context, Object? value) {
    if (value is! Map || value.length != 4) return false;
    T? parse<T extends Enum>(
      List<T> values,
      Object? raw, {
      bool upper = false,
    }) => values
        .where((v) => (upper ? _wire(v).toUpperCase() : _wire(v)) == raw)
        .firstOrNull;
    final code = parse(
      DiagnosticEventCode.values,
      value['event_code'],
      upper: true,
    );
    final stage = parse(DiagnosticStage.values, value['stage']);
    final result = parse(DiagnosticResult.values, value['result']);
    final reason = parse(DiagnosticReason.values, value['reason_code']);
    if (code == null || stage == null || result == null || reason == null) {
      return false;
    }
    event(
      context,
      code,
      context.processRole == DiagnosticProcessRole.nse
          ? DiagnosticComponent.nse
          : code == DiagnosticEventCode.callkitReport
          ? DiagnosticComponent.calls
          : DiagnosticComponent.runtime,
      stage,
      result,
      reason: reason,
    );
    return true;
  }

  /// Compatibility adapter: the finite legacy privacy vocabulary is retained.
  void legacy(
    String message, {
    bool failure = false,
    DiagnosticLevel level = DiagnosticLevel.info,
  }) {
    final safe = sanitizedDiagnostic(message, failure: failure);
    _emit(
      '[${DateTime.now().toUtc().toIso8601String()}][${level.name.toUpperCase()}] $safe',
    );
  }

  void event(
    DiagnosticContext context,
    DiagnosticEventCode code,
    DiagnosticComponent component,
    DiagnosticStage stage,
    DiagnosticResult result, {
    DiagnosticReason reason = DiagnosticReason.none,
    DiagnosticLevel? level,
    Duration? elapsed,
    int? attempt,
    bool? retryable,
    int? endpointSlot,
    int? candidates,
    int? httpStatus,
    DiagnosticSizeRange? sizeRange,
    DiagnosticAttachment? attachment,
    DiagnosticCheckpoint? checkpoint,
    DiagnosticFailureKind? failureKind,
    int? count,
    DiagnosticSink? healthWriter,
  }) {
    final severity =
        level ??
        switch (result) {
          DiagnosticResult.failed => DiagnosticLevel.error,
          DiagnosticResult.deferred ||
          DiagnosticResult.cancelled => DiagnosticLevel.warn,
          _ => DiagnosticLevel.info,
        };
    if (_emitting || !_enabled(severity)) return;
    final encoded = jsonEncode({
      'schema_version': 1,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'level': severity.name.toUpperCase(),
      'event_code': _wire(code).toUpperCase(),
      'component': _wire(component),
      'operation_id': context.operationId,
      if (context.parentOperationId != null)
        'parent_operation_id': context.parentOperationId,
      'process_role': _wire(context.processRole),
      'run_id': context.runId,
      'stage': _wire(stage),
      'result': _wire(result),
      'reason_code': _wire(
        result == DiagnosticResult.failed && reason == DiagnosticReason.none
            ? DiagnosticReason.unclassifiedError
            : reason,
      ),
      if (elapsed != null)
        'elapsed_ms': elapsed.inMilliseconds.clamp(0, 99999999),
      if (attempt != null) 'attempt': attempt.clamp(1, 9999),
      'retryable': ?retryable,
      if (endpointSlot != null)
        'endpoint_slot': 'relay-${endpointSlot.clamp(1, 9999)}',
      if (candidates != null) 'candidates': candidates.clamp(0, 9999),
      if (httpStatus != null && httpStatus >= 100 && httpStatus <= 599)
        'http_status': httpStatus,
      if (sizeRange != null) 'size_range': _wire(sizeRange),
      if (attachment != null) 'attachment': _wire(attachment),
      if (checkpoint != null) 'checkpoint': _wire(checkpoint),
      if (failureKind != null) 'failure_kind': _wire(failureKind),
      if (count != null) 'count': count.clamp(0, 2147483647),
    });
    if (healthWriter != null && code == DiagnosticEventCode.loggerHealth) {
      healthWriter(encoded);
    } else {
      _emit(encoded);
    }
  }

  void _emit(String encoded) {
    if (_emitting) return;
    _emitting = true;
    try {
      try {
        _console(encoded);
      } catch (_) {
        /* Never recurse into diagnostics. */
      }
      try {
        _file(encoded);
      } catch (_) {
        /* Independent sink, fail closed. */
      }
    } finally {
      _emitting = false;
    }
  }
}
