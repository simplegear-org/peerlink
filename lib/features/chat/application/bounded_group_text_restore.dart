// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:typed_data';
import '../../../core/messaging/inbound_execution.dart';
import '../../../core/relay/bounded_blob_download.dart';
import '../../../core/runtime/structured_diagnostic.dart';
import '../../media/application/bounded_media_storage.dart';
import '../../media/application/local_media_access.dart';

/// Required text precedes Chat commit/ACK. Only ciphertext enters a disposable
/// canonical stage; group authentication and UTF-8 decoding precede publication.
class BoundedGroupTextRestore {
  const BoundedGroupTextRestore({
    required this.download,
    required this.storage,
    required this.decrypt,
  });
  static const maxCipherBytes = 64 * 1024;
  static const cryptoReserve = Duration(seconds: 2);
  final BoundedBlobDownloadPort download;
  final BoundedMediaStorage storage;
  final Future<Uint8List?> Function(String group, Uint8List bytes) decrypt;

  Future<String> restore({
    required String groupId,
    required String blobId,
    required InboundExecution execution,
    List<String>? relayServers,
  }) async {
    LocalMediaLease? stage;
    try {
      final result = await execution.diagnostic.trace(
        DiagnosticEventCode.relayFetch,
        DiagnosticComponent.relay,
        DiagnosticStage.download,
        () async {
          execution.check(network: true);
          final remainingBytes =
              (execution.limits.maxBlobBytes - execution.blobBytes).clamp(
                0,
                maxCipherBytes,
              );
          if (remainingBytes == 0) {
            execution.diagnostic.event(
              DiagnosticEventCode.relayFetch,
              DiagnosticComponent.relay,
              DiagnosticStage.admission,
              DiagnosticResult.deferred,
              checkpoint: DiagnosticCheckpoint.groupTextBudget,
              reason: DiagnosticReason.mediaDeferred,
            );
            throw const InboundStopped(
              InboundRunStatus.retryRequired,
              reason: DiagnosticReason.mediaDeferred,
            );
          }
          if (execution.remaining < cryptoReserve) {
            execution.diagnostic.event(
              DiagnosticEventCode.relayFetch,
              DiagnosticComponent.relay,
              DiagnosticStage.admission,
              DiagnosticResult.deferred,
              checkpoint: DiagnosticCheckpoint.groupTextDeadline,
              reason: DiagnosticReason.nseExpiration,
            );
            throw const InboundStopped(InboundRunStatus.deadlineReached);
          }
          stage = await storage.createEncryptedDownload();
          execution.check(network: true);
          final result = await download.downloadBlobBounded(
            blobId,
            execution,
            destination: stage!.path,
            maxBytes: remainingBytes,
            relayServers: relayServers,
          );
          execution.check();
          if (result.status != BoundedBlobStatus.complete) {
            throw InboundStopped(
              switch (result.status) {
                BoundedBlobStatus.cancelled => InboundRunStatus.cancelled,
                BoundedBlobStatus.deadlineReached =>
                  InboundRunStatus.deadlineReached,
                BoundedBlobStatus.storageUnavailable =>
                  InboundRunStatus.storageUnavailable,
                _ => InboundRunStatus.retryRequired,
              },
              reason: switch (result.status) {
                BoundedBlobStatus.invalid => DiagnosticReason.invalidEnvelope,
                BoundedBlobStatus.networkUnavailable =>
                  DiagnosticReason.relayUnavailable,
                BoundedBlobStatus.partial => DiagnosticReason.mediaDeferred,
                _ => null,
              },
            );
          }
          return storage.readEncryptedDownload(stage!.path, remainingBytes);
        },
        checkpoint: DiagnosticCheckpoint.groupTextBlob,
      );
      return await execution.diagnostic.trace(
        DiagnosticEventCode.messageDecrypt,
        DiagnosticComponent.chat,
        DiagnosticStage.decrypt,
        () async {
          execution.check();
          if (execution.remaining < cryptoReserve) {
            throw const InboundStopped(InboundRunStatus.deadlineReached);
          }
          if (result.length < 4 ||
              ascii.decode(result.sublist(0, 4), allowInvalid: true) !=
                  'PLG2') {
            throw const FormatException('Authenticated group text required');
          }
          final plain = await decrypt(groupId, result);
          execution.check();
          if (plain == null) {
            throw const InboundStopped(
              InboundRunStatus.retryRequired,
              reason: DiagnosticReason.decryptDeferred,
            );
          }
          return utf8.decode(plain);
        },
        classify: (error) => error is DiagnosticFailure
            ? error.diagnosticReason
            : DiagnosticReason.authenticationFailure,
        checkpoint: DiagnosticCheckpoint.groupTextBlob,
      );
    } finally {
      if (stage != null) {
        await execution.diagnostic.trace(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.cleanup,
          stage!.release,
          checkpoint: DiagnosticCheckpoint.groupTextBlob,
        );
      }
    }
  }
}
