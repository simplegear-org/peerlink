import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';

class SqliteReliableDeliveryLedger implements ReliableAtomicDeliveryLedger {
  @override
  Future<bool> markDeliveredIfAbsent(String envelopeId) =>
      ChatDatabaseService.runWithRecovery(
        (database) => database.markDeliveredEnvelopeIfAbsent(envelopeId),
        operation: 'markDeliveredEnvelopeIfAbsent',
      );
  @override
  Future<bool> contains(String envelopeId) =>
      ChatDatabaseService.runWithRecovery(
        (database) => database.containsDeliveredEnvelope(envelopeId),
        operation: 'containsDeliveredEnvelope',
      );

  @override
  Future<void> markDelivered(String envelopeId) =>
      ChatDatabaseService.runWithRecovery(
        (database) => database.markDeliveredEnvelope(envelopeId),
        operation: 'markDeliveredEnvelope',
      );
}
