// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

void main() {
  test('unhandled Dart errors retain boundary and type with safe export', () {
    final exported = <String>[];
    final logger = DiagnosticLogger(
      console: (_) {},
      file: exported.add,
      enabled: (_) => true,
    );
    final context = logger.context();
    for (final checkpoint in [
      DiagnosticCheckpoint.flutterError,
      DiagnosticCheckpoint.platformError,
      DiagnosticCheckpoint.zoneError,
    ]) {
      context.reportUnhandledFailure(
        StateError('PRIVATE_CANARY /private/key'),
        checkpoint,
      );
    }
    final events = exported.map((line) => jsonDecode(line) as Map).toList();
    expect(events, hasLength(3));
    for (final event in events) {
      expect(event['event_code'], 'RUNTIME_FAILURE');
      expect(event['failure_kind'], 'state_error');
      expect(event['operation_id'], context.operationId);
      expect(event['run_id'], context.runId);
      expect(event['result'], 'failed');
    }
    expect(events.map((e) => e['checkpoint']), [
      'flutter_error',
      'platform_error',
      'zone_error',
    ]);
    expect(exported.join(), isNot(contains('PRIVATE_CANARY')));
    final failing = DiagnosticLogger(
      console: (_) {},
      file: (_) => throw StateError('sink private'),
      enabled: (_) => true,
    ).context();
    expect(
      () => failing.reportUnhandledFailure(
        StateError('private'),
        DiagnosticCheckpoint.zoneError,
      ),
      returnsNormally,
    );
  });

  test('media preparation failures classify finite producer reasons', () async {
    final cases = {
      'Legacy media has no durable consumer':
          DiagnosticReason.mediaReferenceUnresolved,
      'Frozen legacy media inventory changed':
          DiagnosticReason.mediaInventoryChanged,
      'Legacy media changed after promotion':
          DiagnosticReason.mediaSourceChanged,
      'Legacy media source changed type': DiagnosticReason.mediaSourceUnsafe,
      'Media migration validation failed': DiagnosticReason.integrityMismatch,
      'Media inventory limit exceeded':
          DiagnosticReason.boundedStateLimitExceeded,
    };
    final lines = <String>[];
    final context = DiagnosticLogger(
      console: (_) {},
      file: lines.add,
      enabled: (_) => true,
    ).context();
    for (final entry in cases.entries) {
      await expectLater(
        context.trace<void>(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          () => throw StateError(entry.key),
          checkpoint: DiagnosticCheckpoint.mediaLegacyMigration,
          captureFailure: true,
        ),
        throwsA(
          isA<DiagnosticException>().having(
            (e) => e.diagnosticReason,
            'reason',
            entry.value,
          ),
        ),
      );
    }
    expect(lines.join(), isNot(contains('unclassified_error')));
    expect(lines.join(), isNot(contains('Legacy media')));
  });
  test(
    'platform failures use closed producer codes without raw details',
    () async {
      final cases = <PlatformException, DiagnosticReason>{
        PlatformException(
          code: 'Unexpected security result code',
          details: -34018,
        ): DiagnosticReason.keychainEntitlementMissing,
        PlatformException(
          code: 'Unexpected security result code',
          details: -25308,
        ): DiagnosticReason.protectedStateDenied,
        PlatformException(
          code: 'Unexpected security result code',
          details: -25293,
        ): DiagnosticReason.keychainAccessDenied,
        PlatformException(
          code: 'Unexpected security result code',
          details: 'PRIVATE_CANARY',
        ): DiagnosticReason.keychainUnavailable,
        PlatformException(code: 'storage_unavailable'):
            DiagnosticReason.storageUnavailable,
        PlatformException(code: 'storage_protection_invalid_root'):
            DiagnosticReason.invalidCanonicalRoot,
        PlatformException(code: 'storage_protection_root_missing'):
            DiagnosticReason.rootMissing,
        PlatformException(code: 'storage_protection_limit'):
            DiagnosticReason.boundedStateLimitExceeded,
        PlatformException(code: 'storage_protection_class_mismatch'):
            DiagnosticReason.protectionClassMismatch,
        PlatformException(code: 'storage_protection_full'):
            DiagnosticReason.storageFull,
        PlatformException(code: 'storage_protection_permission_denied'):
            DiagnosticReason.permissionDenied,
        PlatformException(code: 'CAUGHT_ERROR'):
            DiagnosticReason.nativeWorkloadFailed,
        PlatformException(code: 'INCORRECT_MAC'):
            DiagnosticReason.authenticationFailure,
        PlatformException(code: 'UNSUPPORTED_ALGORITHM'):
            DiagnosticReason.encryptionFailed,
        PlatformException(
          code: 'PRIVATE_CANARY',
          message: 'PRIVATE_CANARY',
          details: -25308,
        ): DiagnosticReason.unclassifiedError,
      };
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: lines.add,
        file: (_) => throw StateError('PRIVATE_CANARY'),
        enabled: (_) => true,
      ).context();
      for (final entry in cases.entries) {
        try {
          await context.trace<void>(
            DiagnosticEventCode.storageAdmission,
            DiagnosticComponent.storage,
            DiagnosticStage.admission,
            () => throw entry.key,
            captureFailure: true,
          );
          fail('Expected failure');
        } on DiagnosticException catch (error) {
          expect(error.diagnosticReason, entry.value);
          expect(
            error.diagnosticDetails.supportText,
            isNot(contains('PRIVATE_CANARY')),
          );
        }
      }
      expect(lines.join(), isNot(contains('PRIVATE_CANARY')));
    },
  );
  test(
    'captured failure preserves finite fields without exception text',
    () async {
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: lines.add,
        file: (_) => throw StateError('unavailable destination'),
        enabled: (_) => true,
      ).context();
      DiagnosticException? observed;
      try {
        await context.trace<void>(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          () => throw StateError('private/path/key-canary'),
          captureFailure: true,
        );
      } on DiagnosticException catch (error) {
        observed = error;
      }
      final detail = observed!.diagnosticDetails;
      expect(detail.operationId, context.operationId);
      expect(detail.processRole, DiagnosticProcessRole.runner);
      expect(detail.reason, DiagnosticReason.unclassifiedError);
      expect(detail.result, DiagnosticResult.failed);
      final failure = lines.map((s) => jsonDecode(s) as Map).last;
      expect(failure['operation_id'], detail.operationId);
      expect(detail.supportText, contains('STORAGE_ADMISSION'));
      expect(detail.supportText, contains('unclassified_error'));
      expect(
        '${detail.supportText} $observed ${lines.join()}',
        isNot(contains('canary')),
      );
    },
  );

  test(
    'outer trace preserves inner location, reason and correlation',
    () async {
      final context = DiagnosticLogger(
        console: (_) {},
        file: (_) {},
        enabled: (_) => true,
      ).context();
      final inner = context.child();
      try {
        await context.trace<void>(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          () => inner.trace<void>(
            DiagnosticEventCode.storageIntegrity,
            DiagnosticComponent.storage,
            DiagnosticStage.integrity,
            () => throw StateError('secret'),
            classify: (_) => DiagnosticReason.integrityFailure,
            captureFailure: true,
            checkpoint: DiagnosticCheckpoint.storageSourceValidation,
          ),
          captureFailure: true,
        );
        fail('Expected denial');
      } on DiagnosticException catch (error) {
        expect(error.diagnosticDetails.operationId, inner.operationId);
        expect(error.diagnosticDetails.stage, DiagnosticStage.integrity);
        expect(error.diagnosticReason, DiagnosticReason.integrityFailure);
        expect(
          error.diagnosticDetails.checkpoint,
          DiagnosticCheckpoint.storageSourceValidation,
        );
        expect(
          error.diagnosticDetails.supportText,
          contains('checkpoint: storage_source_validation'),
        );
        expect(
          error.diagnosticDetails.failureKind,
          DiagnosticFailureKind.stateError,
        );
      }
    },
  );
  test(
    'captured kinds and checkpoint never retain exception or worker text',
    () async {
      final failures = <Object>[
        StateError('PRIVATE_CANARY'),
        ArgumentError.value('PRIVATE_CANARY', 'PRIVATE_CANARY'),
        const FormatException('PRIVATE_CANARY'),
        const FileSystemException('PRIVATE_CANARY', '/PRIVATE_CANARY'),
        RemoteError('PRIVATE_CANARY', 'PRIVATE_CANARY'),
      ];
      final kinds = [
        DiagnosticFailureKind.stateError,
        DiagnosticFailureKind.argumentError,
        DiagnosticFailureKind.formatError,
        DiagnosticFailureKind.fileSystemError,
        DiagnosticFailureKind.workerError,
      ];
      for (var index = 0; index < failures.length; index++) {
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: lines.add,
          file: (_) => throw StateError('PRIVATE_CANARY'),
          enabled: (_) => true,
        ).context();
        try {
          await context.trace<void>(
            DiagnosticEventCode.migrationCheckpoint,
            DiagnosticComponent.storage,
            DiagnosticStage.checkpoint,
            () => throw failures[index],
            checkpoint: DiagnosticCheckpoint.storageApplicationOpen,
            captureFailure: true,
          );
          fail('Expected failure');
        } on DiagnosticException catch (failure) {
          expect(failure.diagnosticDetails.failureKind, kinds[index]);
          expect(
            failure.diagnosticDetails.checkpoint,
            DiagnosticCheckpoint.storageApplicationOpen,
          );
          expect(failure.diagnosticDetails.operationId, context.operationId);
          expect(
            '${failure.diagnosticDetails.supportText} $failure ${lines.join()}',
            isNot(contains('PRIVATE_CANARY')),
          );
          final record = lines
              .map((line) => jsonDecode(line) as Map)
              .lastWhere(
                (record) => record['event_code'] == 'MIGRATION_CHECKPOINT',
              );
          expect(record['failure_kind'], isA<String>());
          expect(record['checkpoint'], 'storage_application_open');
        }
      }
    },
  );
  test('non-capturing traces keep original exception identity', () async {
    final context = DiagnosticLogger(
      console: (_) {},
      file: (_) {},
      enabled: (_) => true,
    ).context();
    final original = ArgumentError('PRIVATE_CANARY');
    await expectLater(
      context.trace<void>(
        DiagnosticEventCode.migrationCheckpoint,
        DiagnosticComponent.storage,
        DiagnosticStage.checkpoint,
        () => throw original,
        checkpoint: DiagnosticCheckpoint.storageApplicationOpen,
      ),
      throwsA(same(original)),
    );
  });
  test('known migration guards are classified without weakening failures', () {
    expect(
      classifyDiagnosticError(StateError('Unsupported migration source table')),
      DiagnosticReason.legacySchemaUnsupported,
    );
    expect(
      classifyDiagnosticError(
        StateError('Legacy history migration is incomplete'),
      ),
      DiagnosticReason.legacyDataUnmigrated,
    );
    expect(
      classifyDiagnosticError(
        StateError('Unvalidated legacy source blocks cleanup'),
      ),
      DiagnosticReason.migrationSourceUnvalidated,
    );
    expect(
      classifyDiagnosticError(
        StateError('Ambiguous picker sources block canonical cleanup'),
      ),
      DiagnosticReason.mediaSourcesAmbiguous,
    );
    expect(
      classifyDiagnosticError(StateError('PRIVATE_CANARY')),
      DiagnosticReason.unclassifiedError,
    );
  });
}
