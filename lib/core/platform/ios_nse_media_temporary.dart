// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';

/// Only the native engine's entrypoint arguments supply this Class C directory.
/// APNs/domain/configuration data must never select it. Native owns its lifetime;
/// CanonicalMediaStore owns runtime children and ciphertext leases within it.
Future<Directory> existingNseMediaTemporary(
  List<String> nativeArguments,
) async {
  final path = await AppFileLogger.context.trace<String>(
    DiagnosticEventCode.storageAdmission,
    DiagnosticComponent.storage,
    DiagnosticStage.validation,
    () {
      if (nativeArguments.length != 1) {
        throw StateError('Invalid shared storage capability');
      }
      final path = nativeArguments.single;
      if (!Directory(path).isAbsolute ||
          !RegExp(
            r'^peerlink-nse-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
            caseSensitive: false,
          ).hasMatch(path.split('/').last)) {
        throw StateError('Unsafe shared storage entry');
      }
      return path;
    },
    checkpoint: DiagnosticCheckpoint.nseTemporaryPathShape,
  );
  await AppFileLogger.context.trace<void>(
    DiagnosticEventCode.storageAdmission,
    DiagnosticComponent.storage,
    DiagnosticStage.validation,
    () async {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw StateError('Unsafe shared storage entry');
      }
    },
    checkpoint: DiagnosticCheckpoint.nseTemporaryEntryType,
  );
  final directory = Directory(path);
  await AppFileLogger.context.trace<void>(
    DiagnosticEventCode.storageAdmission,
    DiagnosticComponent.storage,
    DiagnosticStage.validation,
    () async {
      if (await directory.resolveSymbolicLinks() != path) {
        throw StateError('Unsafe shared storage entry');
      }
    },
    checkpoint: DiagnosticCheckpoint.nseTemporaryCanonicalPath,
  );
  return directory;
}
