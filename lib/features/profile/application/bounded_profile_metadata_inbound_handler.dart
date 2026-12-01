// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'profile_metadata_inbound_handler.dart';
import 'profile_metadata_service.dart';

/// Profile's bounded inbound adapter. Reliable owns sender authentication;
/// Chat owns current scope/access admission. No transport or identity writes.
class BoundedProfileMetadataInboundHandler
    implements ProfileMetadataInboundHandler {
  const BoundedProfileMetadataInboundHandler({
    required this.execution,
    required this.commit,
  });
  final InboundExecution execution;
  final Future<void> Function(String peerId, ProfileUsernameUpdate update)
  commit;

  @override
  Future<void> handleIncomingUsernameUpdate(
    String senderPeerId,
    String payloadRaw,
  ) => execution.diagnostic.trace(
    DiagnosticEventCode.chatInboundDispatch,
    DiagnosticComponent.chat,
    DiagnosticStage.persist,
    () async {
      execution.check();
      ProfileUsernameUpdate update;
      try {
        update = ProfileMetadataService.decodeUsernameUpdate(payloadRaw);
      } on FormatException {
        throw const InboundStopped(
          InboundRunStatus.retryRequired,
          reason: DiagnosticReason.invalidConfiguration,
        );
      }
      try {
        await commit(senderPeerId, update);
      } on InboundStopped {
        rethrow;
      } catch (failure) {
        final classified = classifyDiagnosticError(failure);
        throw InboundStopped(
          InboundRunStatus.retryRequired,
          reason: classified == DiagnosticReason.unclassifiedError
              ? DiagnosticReason.storageUnavailable
              : classified,
        );
      }
      execution.check();
    },
    checkpoint: DiagnosticCheckpoint.chatControlProfileUsername,
  );
}
