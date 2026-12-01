// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:typed_data';
import '../../../core/messaging/inbound_execution.dart';
import '../../../core/relay/bounded_blob_download.dart';
import '../../../core/relay/relay_media_transfer_service.dart';
import '../../media/application/local_media_access.dart';
import '../domain/message.dart';
import '../domain/relay_media_retention_policy.dart';
import 'chat_outbound_codec.dart';

/// Optional attachment work, invoked after the batch's durable ACKs. Transport,
/// crypto, canonical persistence and message publication retain their owners.
class BoundedChatMediaRestore {
  BoundedChatMediaRestore({
    required this.download,
    required this.codec,
    required this.createStage,
    required this.readStage,
    required this.decryptDirect,
    required this.decryptGroup,
    required this.save,
    required this.publish,
    required this.retries,
    required this.fail,
    required this.recover,
  });
  final BoundedBlobDownloadPort download;
  final ChatOutboundCodec codec;
  final Future<LocalMediaLease> Function() createStage;
  final Future<Uint8List> Function(String path, int maxBytes) readStage;

  /// Raw existing session crypto, after validated PLDM1 framing.
  final Future<Uint8List> Function(
    String peer,
    Uint8List bytes,
    InboundExecution execution,
  )
  decryptDirect;
  final Future<Uint8List?> Function(String group, Uint8List bytes) decryptGroup;
  final Future<String> Function(Message message, Uint8List bytes) save;
  final Future<void> Function(Message message, String path) publish;
  final Future<void> Function(Message message, String phase) fail;
  final RelayMediaRetryCoordinator retries;
  final Future<String?> Function(Message message) recover;

  static const maxCipherBytes = 8 * 1024 * 1024;
  static const cryptoReserve = Duration(seconds: 2);

  Future<BoundedBlobResult> restore(
    Message message,
    InboundExecution execution,
  ) async {
    LocalMediaLease? stage;
    var phase = 'download';
    try {
      execution.check();
      if ((message.localFilePath ?? '').isNotEmpty) {
        return const BoundedBlobResult(BoundedBlobStatus.complete);
      }
      final size = message.fileSizeBytes;
      if (size != null &&
          size > 0 &&
          size <= maxCipherBytes &&
          execution.remaining >= cryptoReserve) {
        phase = 'recover';
        final recovered = await recover(message);
        execution.check();
        if (recovered != null) {
          phase = 'publish';
          await publish(message, recovered);
          await retries.clear(message.peerId, message.id);
          return const BoundedBlobResult(BoundedBlobStatus.complete);
        }
        phase = 'download';
      }
      if (const RelayMediaRetentionPolicy().hasExpired(
        message,
        now: DateTime.now(),
      )) {
        return const BoundedBlobResult(BoundedBlobStatus.partial);
      }
      // Known small compact authenticated formats only. Legacy JSON crypto
      // overhead cannot be inferred safely; it is handled by normal foreground.
      if (size == null ||
          size <= 0 ||
          size > maxCipherBytes - 4096 ||
          size + 4096 > execution.limits.maxBlobBytes - execution.blobBytes ||
          execution.remaining < cryptoReserve) {
        return const BoundedBlobResult(BoundedBlobStatus.partial);
      }
      final group = codec.parseGroupBlobTransferId(message.transferId);
      final direct = codec.parseDirectBlobTransferId(message.transferId);
      final blobId = group?.blobId ?? direct?.blobId;
      if (blobId == null) {
        return const BoundedBlobResult(BoundedBlobStatus.invalid);
      }
      stage = await createStage();
      execution.check(network: true);
      final result = await download.downloadBlobBounded(
        blobId,
        execution,
        destination: stage.path,
        maxBytes: size + 4096,
        relayServers: group?.blobRelayServers ?? direct?.blobRelayServers,
      );
      if (result.status == BoundedBlobStatus.invalid) {
        phase = 'decrypt';
        throw const FormatException('Invalid encrypted response');
      }
      if (result.status != BoundedBlobStatus.complete) return result;
      execution.check();
      if (execution.remaining < cryptoReserve) {
        return const BoundedBlobResult(BoundedBlobStatus.partial);
      }
      final encrypted = await readStage(stage.path, size + 4096);
      phase = 'decrypt';
      Uint8List? plain;
      if (group != null) {
        if (encrypted.length < 4 ||
            ascii.decode(encrypted.sublist(0, 4), allowInvalid: true) !=
                'PLG2') {
          throw const FormatException('Unsupported authenticated group format');
        }
        plain = await decryptGroup(group.groupId, encrypted);
      } else {
        if (encrypted.length < 5 ||
            ascii.decode(encrypted.sublist(0, 5), allowInvalid: true) !=
                'PLDM1') {
          throw const FormatException(
            'Unsupported authenticated direct format',
          );
        }
        plain = await decryptDirect(
          direct!.peerId,
          Uint8List.sublistView(encrypted, 5),
          execution,
        );
      }
      if (plain == null || plain.length != size) {
        throw const FormatException('Authenticated media size mismatch');
      }
      execution.check();
      if (execution.remaining < cryptoReserve) {
        return const BoundedBlobResult(BoundedBlobStatus.partial);
      }
      phase = 'save';
      final path = await save(message, plain);
      execution.check();
      phase = 'publish';
      await publish(message, path);
      await retries.clear(message.peerId, message.id);
      return BoundedBlobResult(BoundedBlobStatus.complete, bytes: result.bytes);
    } on InboundStopped catch (stopped) {
      return BoundedBlobResult(switch (stopped.status) {
        InboundRunStatus.cancelled => BoundedBlobStatus.cancelled,
        InboundRunStatus.deadlineReached => BoundedBlobStatus.deadlineReached,
        InboundRunStatus.storageUnavailable =>
          BoundedBlobStatus.storageUnavailable,
        _ => BoundedBlobStatus.partial,
      });
    } catch (_) {
      // Decrypt/save/publication failures are terminal in the existing queue.
      // Never relabel them as download availability and restart the network.
      if (phase != 'download') {
        await fail(message, phase);
        await retries.recordFailure(
          peerId: message.peerId,
          messageId: message.id,
          errorKind: phase == 'decrypt'
              ? RelayMediaRestoreFailureKind.decryptFailed
              : RelayMediaRestoreFailureKind.saveFailed,
        );
      }
      return BoundedBlobResult(
        phase == 'decrypt'
            ? BoundedBlobStatus.invalid
            : BoundedBlobStatus.storageUnavailable,
      );
    } finally {
      await stage?.release();
    }
  }
}
