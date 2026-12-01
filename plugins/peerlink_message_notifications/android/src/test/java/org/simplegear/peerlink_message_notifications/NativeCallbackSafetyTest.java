// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import static org.junit.Assert.*;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Looper;
import java.time.Duration;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class NativeCallbackSafetyTest {
  private Context context;
  private SharedPreferences actions;
  @Before public void setup() {
    context = RuntimeEnvironment.getApplication();
    actions = context.getSharedPreferences("peerlink_call_decline_actions", 0);
    actions.edit().clear().commit();
  }
  @Test public void receiverStorageFailureDoesNotEscapeOrReset() throws Exception {
    actions.edit().putString("sealed_v1", "corrupt").commit();
    new PeerlinkCallDeclineReceiver().onReceive(context,
        new Intent().setData(android.net.Uri.parse("peerlink://call?callerUserId=peer&callId=call")));
    CountDownLatch drained = new CountDownLatch(1);
    NativeActionWork.submit(drained::countDown, drained::countDown);
    assertTrue(drained.await(5, TimeUnit.SECONDS));
    assertEquals("corrupt", actions.getString("sealed_v1", null));
  }
  @Test public void stoppedJobCannotThrowWhenStorageIsUnavailable() {
    actions.edit().putString("sealed_v1", "corrupt").commit();
    PeerlinkCallDeclineJob job = org.robolectric.Robolectric.buildService(PeerlinkCallDeclineJob.class).create().get();
    assertFalse(job.onStopJob(null));
    assertEquals("corrupt", actions.getString("sealed_v1", null));
  }
  @Test public void migrationGateStopsDeclineJobBeforeQueueOrEngine() {
    new java.io.File(context.getFilesDir(), "peerlink/migration/exclusive-ready-v2").delete();
    actions.edit().putString("sealed_v1", "unchanged").commit();
    PeerlinkCallDeclineJob job = org.robolectric.Robolectric.buildService(PeerlinkCallDeclineJob.class).create().get();
    assertFalse(job.onStartJob(null));
    assertEquals("unchanged", actions.getString("sealed_v1", null));
    job.onDestroy();
  }
  @Test public void unreadableQueueIsNotAcknowledged() {
    actions.edit().putString("sealed_v1", "corrupt").commit();
    assertThrows(IllegalStateException.class, () -> PeerlinkCallDeclineJob.ack(context, "call"));
    assertEquals("corrupt", actions.getString("sealed_v1", null));
  }
  @Test public void activeJobPreventsForegroundClaimBeforeAnyStorageAccess() {
    actions.edit().putString("sealed_v1", "corrupt").commit();
    assertTrue(PeerlinkMessageNotificationsPlugin.tryAcquireCallDeclineJobMessagingRuntime());
    try {
      assertFalse(PeerlinkCallDeclineJob.claimForeground(context, "call"));
      assertFalse(PeerlinkMessageNotificationsPlugin.tryAcquireForegroundMessagingRuntime());
    } finally {
      PeerlinkMessageNotificationsPlugin.releaseCallDeclineJobMessagingRuntime();
    }
    assertEquals("corrupt", actions.getString("sealed_v1", null));
  }
  @Test public void unreadableBlockPolicyNeverPresentsCall() {
    context.getSharedPreferences("peerlink_access_control", 0).edit()
        .putString("sealed_v1", "corrupt").commit();
    assertThrows(RuntimeException.class, () -> PeerlinkCallNotificationRenderer.show(context,
        java.util.Map.of("callId", "call", "peerId", "peer")));
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    assertEquals(0, manager.getActiveNotifications().length);
  }
  @Test public void messageAlertSurvivesUnreadableBookkeeping() throws Exception {
    android.content.ComponentName launcher = new android.content.ComponentName(context, "FixtureActivity");
    org.robolectric.shadows.ShadowPackageManager packages = Shadows.shadowOf(context.getPackageManager());
    packages.addActivityIfNotPresent(launcher);
    android.content.IntentFilter filter = new android.content.IntentFilter(Intent.ACTION_MAIN);
    filter.addCategory(Intent.CATEGORY_LAUNCHER);
    packages.addIntentFilterForActivity(launcher, filter);
    assertNotNull(context.getPackageManager().getLaunchIntentForPackage(context.getPackageName()));
    context.getSharedPreferences("peerlink_message_notifications", 0).edit()
        .putString("sealed_v1", "corrupt").commit();
    PeerlinkMessageNotificationsPlugin plugin = new PeerlinkMessageNotificationsPlugin();
    org.robolectric.util.ReflectionHelpers.setField(plugin, "context", context);
    java.lang.reflect.Method show = PeerlinkMessageNotificationsPlugin.class.getDeclaredMethod(
        "show", String.class, String.class, String.class, String.class);
    show.setAccessible(true);
    show.invoke(plugin, "chat", "title", "body", "message");
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    assertEquals(1, manager.getActiveNotifications().length);
    assertEquals("corrupt", context.getSharedPreferences("peerlink_message_notifications", 0)
        .getString("sealed_v1", null));
  }
  @Test public void knownCallAlertCancelsEvenWhenBookkeepingFails() {
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    manager.createNotificationChannel(new NotificationChannel("test", "test", 3));
    manager.notify("call".hashCode(), new Notification.Builder(context, "test")
        .setSmallIcon(android.R.drawable.sym_call_incoming).build());
    context.getSharedPreferences("peerlink_call_notifications", 0).edit()
        .putString("sealed_v1", "corrupt").commit();
    assertThrows(RuntimeException.class, () -> PeerlinkCallNotificationRenderer.cancel(context, "call"));
    assertEquals(0, manager.getActiveNotifications().length);
  }
  @Test public void callbackDeadlineFinishesOnceEvenWhenWorkerStalls() throws Exception {
    CountDownLatch started = new CountDownLatch(1), unblock = new CountDownLatch(1);
    AtomicInteger finishes = new AtomicInteger();
    NativeActionWork.receive(() -> {
      started.countDown();
      try { unblock.await(5, TimeUnit.SECONDS); }
      catch (InterruptedException failure) { Thread.currentThread().interrupt(); }
    }, finishes::incrementAndGet);
    try {
      assertTrue(started.await(5, TimeUnit.SECONDS));
      Shadows.shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(8));
      assertEquals(1, finishes.get());
    } finally { unblock.countDown(); }
    CountDownLatch drained = new CountDownLatch(1);
    NativeActionWork.submit(drained::countDown, drained::countDown);
    assertTrue(drained.await(5, TimeUnit.SECONDS));
    assertEquals(1, finishes.get());
  }
}
