// SPDX-License-Identifier: MPL-2.0

typedef PendingCallNotificationDecline = ({String peerId, String callId});

abstract interface class CallNotificationDeclineStore {
  Future<bool> declineIncomingPush({
    required String peerId,
    required String callId,
  });
  Future<void> completeNotificationDecline({
    required String peerId,
    required String callId,
  });

  Future<List<PendingCallNotificationDecline>>
  loadPendingNotificationDeclines();
}
