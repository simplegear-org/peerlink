// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/media/infrastructure/canonical_media_store.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  Object? readFailure;
  Object? writeFailure;
  @override
  Future<String?> read(String key) async {
    if (readFailure != null) throw readFailure!;
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (writeFailure != null) throw writeFailure!;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final checkpoint in [
    DiagnosticCheckpoint.mediaBootstrapKey,
    DiagnosticCheckpoint.mediaBootstrapKeyWrite,
    DiagnosticCheckpoint.mediaTemporaryProtection,
  ]) {
    test(
      'media initialization retains $checkpoint without platform secrets',
      () async {
        final root = await Directory.systemTemp.createTemp('media-init-');
        final secrets = _Secrets();
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: lines.add,
          file: lines.add,
          enabled: (_) => true,
        ).context();
        final failure = PlatformException(
          code: 'Unexpected security result code',
          details: -25308,
          message: 'PRIVATE_CANARY',
        );
        final path = '${root.path}/media-test.sqlite';
        StorageService? storage;
        if (checkpoint == DiagnosticCheckpoint.mediaTemporaryProtection) {
          storage = StorageService(
            secretStore: secrets,
            rootDirectoryResolver: () async => root,
          );
          await storage.init();
          await storage.dispose();
        } else {
          sqlite3.open(path).close();
          if (checkpoint == DiagnosticCheckpoint.mediaBootstrapKey) {
            secrets.readFailure = failure;
          }
          if (checkpoint == DiagnosticCheckpoint.mediaBootstrapKeyWrite) {
            secrets.writeFailure = failure;
          }
        }
        await ApplicationPersistence.initialize(directory: root);
        final media = CanonicalMediaStore(
          root: root,
          databasePath: storage == null
              ? path
              : '${root.path}/database/peerlink.sqlite',
          databaseKey: storage == null
              ? null
              : secrets.values[CanonicalDatabase.keyName],
          secrets: secrets,
          nativeCrypto: false,
          capturePreparationFailures: true,
          prepareTemporaryBase: () async => throw failure,
        );
        try {
          await context.run(
            () => context.trace<void>(
              DiagnosticEventCode.migrationCheckpoint,
              DiagnosticComponent.storage,
              DiagnosticStage.checkpoint,
              () => media.initialize(foreground: storage == null),
              checkpoint: DiagnosticCheckpoint.storageMediaOpen,
              captureFailure: true,
            ),
          );
          fail('Expected initialization denial');
        } on DiagnosticException catch (error) {
          expect(error.diagnosticDetails.checkpoint, checkpoint);
          expect(error.diagnosticReason, DiagnosticReason.protectedStateDenied);
          expect(error.diagnosticDetails.operationId, context.operationId);
          expect(
            error.diagnosticDetails.failureKind,
            DiagnosticFailureKind.platformError,
          );
          expect(
            '${error.diagnosticDetails.supportText} ${lines.join()}',
            isNot(contains('PRIVATE_CANARY')),
          );
          expect(lines.join(), isNot(contains(root.path)));
        } finally {
          await media.dispose();
          await ApplicationPersistence.close(directory: root);
          await root.delete(recursive: true);
        }
      },
    );
  }
}
