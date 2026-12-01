// SPDX-License-Identifier: MPL-2.0
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';

void main() {
  final now = DateTime.utc(2026, 10, 28);
  Map<String, dynamic> row(
    String id, {
    String peer = 'p',
    String status = 'completed',
  }) => {
    'id': id,
    'peerId': peer,
    'contactName': 'PRIVATE_CANARY',
    'direction': 'incoming',
    'status': status,
    'startedAt': DateTime.utc(2026, 10, 14).toIso8601String(),
    'endedAt': DateTime.utc(2026, 10, 14, 0, 1).toIso8601String(),
    'durationSeconds': 60,
  };
  test(
    'history union preserves current status and does not replay expired actions',
    () {
      final current = {
        'items': [row('same')],
        'incoming_push_lifecycle': {
          'live': {'at': now.millisecondsSinceEpoch},
        },
      };
      final old = {
        'items': [row('same', status: 'missed'), row('old', status: 'missed')],
        'incoming_push_lifecycle': {
          'expired': {'at': 0},
        },
      };
      final plan = CallLogArchiveRecovery.reconcile(
        current: current,
        historical: old,
        now: now,
      )!;
      expect(plan.added, 1);
      expect(
        plan.items.firstWhere((e) => e['id'] == 'same')['status'],
        'completed',
      );
      expect(plan.importedMissedIds, ['old']);
      expect(
        (current['incoming_push_lifecycle'] as Map).containsKey('live'),
        true,
      );
      expect(
        CallLogArchiveRecovery.reconcile(
          current: {...current, 'items': plan.items},
          historical: old,
          now: now,
        )!.added,
        0,
      );
    },
  );
  test(
    'unexpired historical actions, identity conflicts and unknown fields deny',
    () {
      for (final old in [
        {
          'items': [row('same', peer: 'different')],
        },
        {
          'items': [row('old')],
          'incoming_push_lifecycle': {
            'live': {'at': now.millisecondsSinceEpoch},
          },
        },
        {
          'items': [row('old')],
          'unknown': 'unique',
        },
      ]) {
        expect(
          CallLogArchiveRecovery.reconcile(
            current: {
              'items': [row('same')],
            },
            historical: old,
            now: now,
          ),
          isNull,
        );
      }
    },
  );

  test(
    'explicit archive union preserves full current 200 and historical 152 records',
    () {
      final current = {
        'items': [for (var i = 0; i < 200; i++) row('current-$i')],
      };
      final old = {
        'items': [for (var i = 0; i < 152; i++) row('old-$i')],
      };
      final plan = CallLogArchiveRecovery.reconcile(
        current: current,
        historical: old,
        now: now,
      )!;
      expect(plan.items, hasLength(352));
      expect(plan.added, 152);
      expect(
        CallLogArchiveRecovery.reconcile(
          current: {'items': plan.items},
          historical: old,
          now: now,
        )!.added,
        0,
      );
    },
  );
}
