// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import static org.junit.Assert.*;
import android.app.Activity;
import android.app.ActivityManager;
import android.app.KeyguardManager;
import android.content.Context;
import android.content.Intent;
import io.flutter.embedding.android.FlutterActivity;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;
import org.robolectric.android.controller.ActivityController;
import org.robolectric.util.ReflectionHelpers;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28, shadows = ColdCallDeliveryTest.BackgroundDispatch.class)
public class ColdCallDeliveryTest {
  private Context context;
  private static CountDownLatch dispatched;
  @Implements(value = FlutterFirebaseMessagingBackgroundService.class, isInAndroidSdk = false)
  public static class BackgroundDispatch {
    @Implementation protected static void enqueueMessageProcessing(
        Context context, Intent message, boolean highPriority) {
      dispatched.countDown();
    }
  }
  @Before public void setup() throws Exception {
    context = RuntimeEnvironment.getApplication();
    FlutterFirebaseMessagingActivityState.initialize(context);
    ContextHolder.setApplicationContext(context);
    Shadows.shadowOf((KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE))
        .setKeyguardLocked(false);
    ActivityManager.RunningAppProcessInfo receiverProcess = new ActivityManager.RunningAppProcessInfo(
        context.getPackageName(), 123, new String[] {context.getPackageName()});
    receiverProcess.importance = ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND;
    Shadows.shadowOf((ActivityManager) context.getSystemService(Context.ACTIVITY_SERVICE))
        .setProcesses(Collections.singletonList(receiverProcess));
    File certificate = new File(context.getFilesDir(), "peerlink/migration/exclusive-ready-v2");
    certificate.getParentFile().mkdirs();
    Files.write(certificate.toPath(), "complete".getBytes(StandardCharsets.US_ASCII));
    dispatched = new CountDownLatch(1);
  }
  @Test public void receiverPriorityDoesNotTurnColdCallIntoLostForegroundEvent() throws Exception {
    assertFalse(FlutterFirebaseMessagingUtils.isApplicationForeground(context));
    new FlutterFirebaseMessagingReceiver().onReceive(context, new Intent()
        .putExtra("google.message_id", "fixture-call")
        .putExtra("type", "call_invite").putExtra("callId", "fixture")
        .putExtra("callerUserId", "fixture-peer"));
    assertTrue(dispatched.await(5, TimeUnit.SECONDS));
  }
  @Test public void resumedFlutterHostOwnsForegroundUntilPaused() {
    FlutterFirebaseMessagingActivityState observer = lifecycleObserver();
    Activity activity = new FlutterActivity();
    observer.onActivityResumed(activity);
    try {
      assertTrue("resumed lifecycle is observed", FlutterFirebaseMessagingActivityState.isResumed());
      assertTrue(FlutterFirebaseMessagingUtils.isApplicationForeground(context));
      observer.onActivityPaused(activity);
      assertFalse(FlutterFirebaseMessagingUtils.isApplicationForeground(context));
    } finally { observer.onActivityDestroyed(activity); }
  }
  @Test public void resumedNativeCallScreenUsesBackgroundDeliveryEvenWhenUnlocked() {
    ActivityController<Activity> activity = Robolectric.buildActivity(Activity.class).setup();
    try {
      assertFalse(FlutterFirebaseMessagingUtils.isApplicationForeground(context));
    } finally { activity.pause().stop().destroy(); }
  }
  @Test public void lockedResumedFlutterHostUsesBackgroundDelivery() {
    FlutterFirebaseMessagingActivityState observer = lifecycleObserver();
    Activity activity = new FlutterActivity();
    observer.onActivityResumed(activity);
    try {
      Shadows.shadowOf((KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE))
          .setKeyguardLocked(true);
      assertFalse(FlutterFirebaseMessagingUtils.isApplicationForeground(context));
    } finally { observer.onActivityDestroyed(activity); }
  }
  private FlutterFirebaseMessagingActivityState lifecycleObserver() {
    return ReflectionHelpers.getStaticField(FlutterFirebaseMessagingActivityState.class, "INSTANCE");
  }
}
