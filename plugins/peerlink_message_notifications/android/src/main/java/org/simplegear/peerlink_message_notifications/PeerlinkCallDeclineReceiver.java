// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Explicit, app-private notification action: never starts an Activity. */
public final class PeerlinkCallDeclineReceiver extends BroadcastReceiver {
  @Override public void onReceive(Context context, Intent intent) {
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(context)) return;
    PendingResult pending = goAsync();
    NativeActionWork.receive(() -> handle(context.getApplicationContext(), intent),
        () -> { if (pending != null) pending.finish(); });
  }

  private void handle(Context context, Intent intent) {
    if (intent == null || intent.getData() == null) return;
    String peerId = intent.getData().getQueryParameter("callerUserId");
    String callId = intent.getData().getQueryParameter("callId");
    if (peerId == null || callId == null || peerId.isEmpty() || callId.isEmpty()) return;

    if (!PeerlinkCallDeclineJob.enqueue(context, peerId, callId)) return;
    try {
      PeerlinkCallNotificationRenderer.cancel(context, callId);
    } catch (RuntimeException failure) {
      // The durable decline must still reach Dart/Job if alert bookkeeping fails.
      android.util.Log.w("PeerLinkCallAction", "Call alert bookkeeping unavailable");
    }

    boolean handedToForeground = false;
    if (PeerlinkMessageNotificationsPlugin.hasDeclineListener()
        && PeerlinkCallDeclineJob.claimForeground(context, callId)) {
      handedToForeground = PeerlinkMessageNotificationsPlugin.notifyDecline(peerId, callId);
      if (!handedToForeground) {
        PeerlinkCallDeclineJob.releaseForeground(context, callId);
      }
    }

    // Pending actions run immediately. Foreground-claimed actions are scheduled
    // for their lease expiry, so JobService can never race the current owner.
    PeerlinkCallDeclineJob.schedule(context, false);
  }
}
