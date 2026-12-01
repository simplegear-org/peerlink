// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import static org.junit.Assert.*;
import android.app.KeyguardManager;
import android.app.Notification;
import android.app.NotificationManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Looper;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;
import org.robolectric.util.ReflectionHelpers;
import org.robolectric.util.ReflectionHelpers.ClassParameter;
import org.simplegear.peerlink_storage_protection.ProtectedPreferences;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28, shadows = CallLockscreenPresentationTest.FixturePreferences.class)
public class CallLockscreenPresentationTest {
  // Exercise real encrypted preferences with a JVM key; AndroidKeyStore is
  // unavailable in Robolectric. No production bypass or plaintext fallback.
  @Implements(value = ProtectedPreferences.class, isInAndroidSdk = false)
  public static class FixturePreferences {
    @Implementation public static ProtectedPreferences open(Context context, String name) {
      ProtectedPreferences.Keys keys = create -> new javax.crypto.spec.SecretKeySpec(new byte[32], "AES");
      return ReflectionHelpers.callConstructor(ProtectedPreferences.class,
          ClassParameter.from(android.content.SharedPreferences.class, context.getSharedPreferences(name, 0)),
          ClassParameter.from(String.class, name),
          ClassParameter.from(ProtectedPreferences.Keys.class, keys));
    }
  }
  private Context context;
  private NotificationManager manager;
  @Before public void setup() {
    context = RuntimeEnvironment.getApplication();
    Shadows.shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(
        context.getPackageName() + ".DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION");
    manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    ComponentName launcher = new ComponentName(context, "FixtureActivity");
    Shadows.shadowOf(context.getPackageManager()).addActivityIfNotPresent(launcher);
    IntentFilter filter = new IntentFilter(Intent.ACTION_MAIN);
    filter.addCategory(Intent.CATEGORY_LAUNCHER);
    Shadows.shadowOf(context.getPackageManager()).addIntentFilterForActivity(launcher, filter);
    PeerlinkCallNotificationRenderer.markForeground(true);
  }
  @After public void cleanup() {
    PeerlinkCallNotificationRenderer.clearFlutterCall("first-call");
    PeerlinkCallNotificationRenderer.markForeground(false);
  }

  @Test public void resumedButLockedActivityStillGetsFullscreenCall() {
    Shadows.shadowOf((KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE))
        .setKeyguardLocked(true);
    PeerlinkCallNotificationRenderer.show(context,
        Map.of("callId", "locked-call", "peerId", "peer", "callerName", "Contact"));
    assertEquals(1, manager.getActiveNotifications().length);
    Notification notification = manager.getActiveNotifications()[0].getNotification();
    assertNotNull(notification.fullScreenIntent);
    assertEquals(Notification.CATEGORY_CALL, notification.category);
    Intent screen = Shadows.shadowOf(notification.fullScreenIntent).getSavedIntent();
    assertEquals("FixtureActivity", screen.getComponent().getClassName());
    assertEquals(notification.fullScreenIntent, notification.contentIntent);
    assertEquals("locked-call",
        PeerlinkCallNotificationRenderer.admitFullScreenCall(context, screen).callId);
    Intent answer = Shadows.shadowOf(notification.actions[1].actionIntent).getSavedIntent();
    assertEquals(screen.getComponent(), answer.getComponent());
    assertEquals("answer", answer.getData().getQueryParameter("callAction"));
    assertNotNull(PeerlinkCallNotificationRenderer.admitFullScreenCall(context, answer));
    Intent forged = new Intent(screen.getAction(), screen.getData()).setComponent(screen.getComponent());
    assertNull(PeerlinkCallNotificationRenderer.admitFullScreenCall(context, forged));
    PeerlinkCallNotificationRenderer.cancel(context, "unrelated-call");
    assertNotNull(PeerlinkCallNotificationRenderer.admitFullScreenCall(context, screen));
    PeerlinkCallNotificationRenderer.cancel(context, "locked-call");
    assertNull(PeerlinkCallNotificationRenderer.admitFullScreenCall(context, screen));
  }

  @Test public void fullScreenAdmissionExpiresWithInvite() {
    PeerlinkCallNotificationRenderer.markForeground(false);
    PeerlinkCallNotificationRenderer.show(context,
        Map.of("callId", "short-call", "peerId", "peer", "ringingTimeoutMs", 1000));
    Notification notification = manager.getActiveNotifications()[0].getNotification();
    Intent screen = Shadows.shadowOf(notification.fullScreenIntent).getSavedIntent();
    assertNotNull(PeerlinkCallNotificationRenderer.admitFullScreenCall(context, screen));
    Shadows.shadowOf(Looper.getMainLooper()).idleFor(1, TimeUnit.SECONDS);
    assertNull(PeerlinkCallNotificationRenderer.admitFullScreenCall(context, screen));
  }

  @Test public void aRepeatedRingingCallHandsOffOneAlertAndTheNextCallCanRing() {
    Shadows.shadowOf(context.getSystemService(KeyguardManager.class)).setKeyguardLocked(true);
    Map<String, String> first = Map.of("callId", "first-call", "peerId", "peer");
    assertEquals("posted", PeerlinkCallNotificationRenderer.show(context, first));
    assertEquals("already_posted", PeerlinkCallNotificationRenderer.show(context, first));
    assertEquals(1, manager.getActiveNotifications().length);
    PeerlinkCallNotificationRenderer.showFlutterCall(context, "first-call");
    assertEquals(0, manager.getActiveNotifications().length);
    assertEquals("foreground", PeerlinkCallNotificationRenderer.show(context, first));

    PeerlinkCallNotificationRenderer.cancel(context, "first-call");
    PeerlinkCallNotificationRenderer.clearFlutterCall("first-call");
    assertEquals("inactive", PeerlinkCallNotificationRenderer.show(context, first));
    assertEquals("posted", PeerlinkCallNotificationRenderer.show(context,
        Map.of("callId", "second-call", "peerId", "peer")));
    assertEquals(1, manager.getActiveNotifications().length);
  }

  @Test public void unlockedForegroundKeepsExistingInAppPresentation() {
    Shadows.shadowOf((KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE))
        .setKeyguardLocked(false);
    PeerlinkCallNotificationRenderer.show(context, Map.of("callId", "call", "peerId", "peer"));
    assertEquals(0, manager.getActiveNotifications().length);
  }

  @Test public void lockedForegroundStillHonorsBlockedPeersAndEndedCalls() {
    Shadows.shadowOf((KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE))
        .setKeyguardLocked(true);
    ProtectedPreferences.open(context, "peerlink_access_control").edit()
        .putStringSet("blocked_peers", java.util.Set.of("blocked")).commit();
    PeerlinkCallNotificationRenderer.show(context, Map.of("callId", "blocked-call", "peerId", "blocked"));
    PeerlinkCallNotificationRenderer.cancel(context, "ended-call");
    PeerlinkCallNotificationRenderer.show(context, Map.of("callId", "ended-call", "peerId", "allowed"));
    assertEquals(0, manager.getActiveNotifications().length);
  }
}
