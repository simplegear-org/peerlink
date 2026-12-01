// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

/// Rejects delayed invites created with PeerLink's timestamp-based call ID.
///
/// Non-numeric and legacy IDs remain valid because their age cannot be proved.
class CallInviteFreshnessPolicy {
  /// Same window as the caller's unanswered-call timeout. Retry never renews it.
  static const ringingWindow = Duration(seconds: 30);
  const CallInviteFreshnessPolicy({
    required Duration maxAge,
    DateTime Function()? now,
  }) : _maxAge = maxAge,
       _now = now ?? DateTime.now;

  final Duration _maxAge;
  final DateTime Function() _now;

  bool isExpired(String callId) => remaining(callId) == Duration.zero;

  Duration remaining(String callId) {
    final normalizedCallId = callId.trim();
    final timestampUs = int.tryParse(normalizedCallId);
    // PeerLink IDs use DateTime.microsecondsSinceEpoch (16 digits today).
    if (timestampUs == null || normalizedCallId.length < 14) {
      return _maxAge;
    }
    final createdAt = DateTime.fromMicrosecondsSinceEpoch(timestampUs);
    final age = _now().difference(createdAt);
    if (age.isNegative) return _maxAge;
    final left = _maxAge - age;
    return left.isNegative ? Duration.zero : left;
  }
}
