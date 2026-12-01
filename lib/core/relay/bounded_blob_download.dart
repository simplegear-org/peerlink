// SPDX-License-Identifier: MPL-2.0
import '../messaging/inbound_execution.dart';

enum BoundedBlobStatus {
  complete,
  partial,
  deadlineReached,
  cancelled,
  networkUnavailable,
  invalid,
  storageUnavailable,
}

/// Fixed diagnostics only. Complete means transport completion, not authenticated
/// media: the existing crypto owner must still validate before publication.
class BoundedBlobResult {
  const BoundedBlobResult(this.status, {this.bytes = 0});
  final BoundedBlobStatus status;
  final int bytes;
}

abstract interface class BoundedBlobDownloadPort {
  /// Destination is a canonical-owner ciphertext lease. Current JSON/base64 API
  /// has no range/download-chunk/checkpoint support: every attempt truncates it.
  Future<BoundedBlobResult> downloadBlobBounded(
    String blobId,
    InboundExecution execution, {
    required String destination,
    required int maxBytes,
    List<String>? relayServers,
  });
}
