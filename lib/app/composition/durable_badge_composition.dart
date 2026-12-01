// SPDX-License-Identifier: MPL-2.0
import '../badges/durable_badge_snapshot.dart';
import '../../core/runtime/storage_service.dart';
import '../../core/runtime/structured_diagnostic.dart';
import '../../features/chat/infrastructure/chat_database.dart';
import '../../features/calls/infrastructure/call_log_repository.dart';

/// Wires feature-owned readers into the same admitted read-only transaction.
abstract final class DurableBadgeComposition {
  static Future<DurableBadgeSnapshot> read({
    required StorageService storage,
    required DiagnosticContext diagnostic,
    required void Function() check,
  }) => DurableBadgeSnapshot.read(
    storage: storage,
    diagnostic: diagnostic,
    check: check,
    readUnread: ChatDatabase.unreadMessagesCountInSnapshot,
    readMissed: CallLogRepository.loadMissedCallsBadgeCountInSnapshot,
  );
}
