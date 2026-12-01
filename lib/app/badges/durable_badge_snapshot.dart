// SPDX-License-Identifier: MPL-2.0
import '../../core/runtime/storage_service.dart';
import '../../core/runtime/structured_diagnostic.dart';
import 'package:sqlite3/sqlite3.dart';

/// No persisted counter/cache: both feature owners read one canonical snapshot.
class DurableBadgeSnapshot {
  const DurableBadgeSnapshot(this.unread, this.missed);
  static const maxTotal = 2147483647;
  final int unread;
  final int missed;
  int get total => unread + missed;

  static Future<DurableBadgeSnapshot> read({
    required StorageService storage,
    required DiagnosticContext diagnostic,
    required void Function() check,
    required int Function(Database) readUnread,
    required int Function(Database) readMissed,
  }) async {
    check();
    return diagnostic.trace(
      DiagnosticEventCode.notificationPresentation,
      diagnostic.processRole == DiagnosticProcessRole.nse
          ? DiagnosticComponent.nse
          : DiagnosticComponent.runtime,
      DiagnosticStage.read,
      () async {
        final snapshot = await storage.readCanonicalSnapshot((db) {
          check();
          final unread = _readCounter(
            diagnostic,
            DiagnosticComponent.chat,
            DiagnosticCheckpoint.badgeUnread,
            () => readUnread(db),
          );
          check();
          final missed = _readCounter(
            diagnostic,
            DiagnosticComponent.calls,
            DiagnosticCheckpoint.badgeMissed,
            () => readMissed(db),
          );
          if (unread < 0 || missed < 0 || unread + missed > maxTotal) {
            throw StateError('Invalid badge range');
          }
          return DurableBadgeSnapshot(unread, missed);
        });
        check();
        return snapshot;
      },
      checkpoint: DiagnosticCheckpoint.badgeSnapshot,
    );
  }

  static int _readCounter(
    DiagnosticContext context,
    DiagnosticComponent component,
    DiagnosticCheckpoint checkpoint,
    int Function() read,
  ) {
    void event(
      DiagnosticResult result, [
      DiagnosticReason reason = DiagnosticReason.none,
    ]) => context.event(
      DiagnosticEventCode.notificationPresentation,
      component,
      DiagnosticStage.read,
      result,
      reason: reason,
      checkpoint: checkpoint,
    );
    event(DiagnosticResult.start);
    try {
      final value = read();
      event(DiagnosticResult.success);
      return value;
    } catch (error) {
      event(DiagnosticResult.failed, classifyDiagnosticError(error));
      rethrow;
    }
  }
}
