import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/calls/call_invite_freshness_policy.dart';

void main() {
  group('CallInviteFreshnessPolicy', () {
    test(
      'ringing window rejects a 31-second replay but accepts a live invite',
      () {
        final now = DateTime.utc(2026, 10, 22);
        final policy = CallInviteFreshnessPolicy(
          maxAge: CallInviteFreshnessPolicy.ringingWindow,
          now: () => now,
        );
        expect(
          policy.isExpired(
            now
                .subtract(const Duration(seconds: 29))
                .microsecondsSinceEpoch
                .toString(),
          ),
          isFalse,
        );
        expect(
          policy.isExpired(
            now
                .subtract(const Duration(seconds: 31))
                .microsecondsSinceEpoch
                .toString(),
          ),
          isTrue,
        );
        expect(
          policy.remaining(
            now
                .subtract(const Duration(seconds: 10))
                .microsecondsSinceEpoch
                .toString(),
          ),
          const Duration(seconds: 20),
        );
        expect(
          policy.remaining('legacy-call'),
          CallInviteFreshnessPolicy.ringingWindow,
        );
      },
    );
    final now = DateTime.utc(2026, 9, 22, 8, 24);
    final policy = CallInviteFreshnessPolicy(
      maxAge: const Duration(minutes: 2),
      now: () => now,
    );

    test('rejects delayed timestamp-based call IDs', () {
      final callId = now
          .subtract(const Duration(minutes: 3))
          .microsecondsSinceEpoch
          .toString();

      expect(policy.isExpired(callId), isTrue);
    });

    test('accepts current, future, and legacy call IDs', () {
      expect(policy.isExpired(now.microsecondsSinceEpoch.toString()), isFalse);
      expect(
        policy.isExpired(
          now.add(const Duration(minutes: 1)).microsecondsSinceEpoch.toString(),
        ),
        isFalse,
      );
      expect(policy.isExpired('legacy-call-id'), isFalse);
    });
  });
}
