// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import '../runtime/structured_diagnostic.dart';

/// Bounded post-admission status export for the host updater. Not a log sink,
/// DB copy, identity export, root selector or replacement for native admission.
class IosUpdateReadiness {
  static const fileName = 'peerlink-update-ready.json';
  static const kind = 'peerlink_update_readiness';

  static Future<bool> publish({
    required Future<Directory> Function() directory,
    required String buildNumber,
    required DiagnosticContext context,
  }) async {
    try {
      await context.trace(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.completion,
        () async {
          if (!RegExp(r'^[0-9]{1,12}$').hasMatch(buildNumber)) {
            throw StateError('Invalid update readiness configuration');
          }
          final root = await directory();
          if (await root.resolveSymbolicLinks() != root.absolute.path ||
              await FileSystemEntity.type(root.path, followLinks: false) !=
                  FileSystemEntityType.directory) {
            throw StateError('Unsafe update readiness directory');
          }
          final target = File('${root.path}/$fileName');
          final type = await FileSystemEntity.type(
            target.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.notFound) {
            if (type != FileSystemEntityType.file ||
                await target.length() > 1024 ||
                (jsonDecode(await target.readAsString()) as Map)['kind'] !=
                    kind) {
              throw StateError('Foreign update readiness file');
            }
          }
          final stage = File('${target.path}.${context.operationId}.tmp');
          if (await FileSystemEntity.type(stage.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
            throw StateError('Foreign update readiness file');
          }
          try {
            await stage.writeAsString(
              jsonEncode({
                'kind': kind,
                'schema': 1,
                'build_number': buildNumber,
                'bundle_id': 'org.simplegear.peerlinkapp',
                'storage_admitted': true,
                'identity_preserved': true,
                'operation_id': context.operationId,
              }),
              flush: true,
            );
            await stage.rename(target.path);
          } finally {
            if (await stage.exists()) await stage.delete();
          }
        },
        captureFailure: true,
        classify: (failure) {
          if (failure is StateError || failure is TypeError) {
            return DiagnosticReason.invalidConfiguration;
          }
          return classifyDiagnosticError(failure);
        },
      );
      return true;
    } catch (_) {
      // trace recorded the safe failure. Host export failure must not discard
      // admitted storage or prevent an otherwise valid foreground UI startup.
      return false;
    }
  }
}
