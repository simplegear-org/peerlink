// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import static org.junit.Assert.*;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.os.Looper;
import com.google.android.gms.tasks.Task;
import com.google.android.gms.tasks.Tasks;
import com.google.firebase.messaging.RemoteMessage;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import org.junit.Before;
import org.junit.After;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;
import org.robolectric.util.ReflectionHelpers;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class NotificationTapRecoveryTest {
  private FlutterFirebaseMessagingPlugin plugin;
  private FlutterFirebaseMessagingStore store;
  private android.content.SharedPreferences prefs;
  private SecretKey key;
  private final List<Map<?, ?>> opened = new ArrayList<>();
  private final Intent tap = new Intent().putExtra("google.message_id", "message");
  private Activity activity;
  @Before public void setup() throws Exception {
    Context context = RuntimeEnvironment.getApplication();
    ContextHolder.setApplicationContext(context);
    java.io.File readiness = new java.io.File(context.getFilesDir(), "peerlink/migration/exclusive-ready-v2");
    readiness.getParentFile().mkdirs();
    java.nio.file.Files.write(readiness.toPath(), "complete".getBytes(java.nio.charset.StandardCharsets.US_ASCII));
    prefs = context.getSharedPreferences("tap-fixture", Context.MODE_PRIVATE);
    prefs.edit().clear().commit();
    KeyGenerator generator = KeyGenerator.getInstance("AES");
    generator.init(256);
    key = generator.generateKey();
    store = new FlutterFirebaseMessagingStore(prefs, new NotificationEnvelope(create -> key));
    ReflectionHelpers.setStaticField(FlutterFirebaseMessagingStore.class, "instance", store);
    FlutterFirebaseMessagingReceiver.notifications.clear();
    activity = Robolectric.buildActivity(Activity.class).setup().get();
    activity.setIntent(tap);
    BinaryMessenger messenger = new BinaryMessenger() {
      public void send(String channel, ByteBuffer message) { send(channel, message, null); }
      public void send(String channel, ByteBuffer message, BinaryReply reply) {
        message.flip();
        io.flutter.plugin.common.MethodCall call = StandardMethodCodec.INSTANCE.decodeMethodCall(message);
        assertEquals("Messaging#onMessageOpenedApp", call.method);
        opened.add((Map<?, ?>) call.arguments);
      }
      public void setMessageHandler(String channel, BinaryMessageHandler handler) {}
    };
    plugin = new FlutterFirebaseMessagingPlugin();
    ReflectionHelpers.setField(plugin, "mainActivity", activity);
    ReflectionHelpers.setField(plugin, "channel", new MethodChannel(messenger, "fixture"));
  }
  @After public void cleanup() {
    ReflectionHelpers.setStaticField(FlutterFirebaseMessagingStore.class, "instance", null);
    FlutterFirebaseMessagingReceiver.notifications.clear();
  }
  private RemoteMessage message() {
    Bundle bundle = new Bundle();
    bundle.putString("google.message_id", "message");
    bundle.putString("gcm.n.e", "1");
    bundle.putString("gcm.n.body", "synthetic body");
    bundle.putString("chatId", "synthetic peer");
    return new RemoteMessage(bundle);
  }
  @Test public void migrationGateRejectsTapBeforeProtectedStorage() throws Exception {
    java.io.File marker = new java.io.File(RuntimeEnvironment.getApplication().getFilesDir(),
        "peerlink/migration/exclusive-ready-v2");
    assertTrue(marker.delete());
    prefs.edit().putString("sealed_v1", "unchanged").commit();
    assertFalse(plugin.onNewIntent(tap));
    drain();
    assertTrue(opened.isEmpty());
    assertEquals("unchanged", prefs.getString("sealed_v1", null));
  }
  private void drain() throws Exception {
    CountDownLatch drained = new CountDownLatch(1);
    NotificationCallbackWork.persistence.execute(drained::countDown);
    assertTrue(drained.await(5, TimeUnit.SECONDS));
    Shadows.shadowOf(Looper.getMainLooper()).idle();
  }
  @SuppressWarnings("unchecked")
  private Map<String, Object> initial() throws Exception {
    java.lang.reflect.Method method = FlutterFirebaseMessagingPlugin.class.getDeclaredMethod("getInitialMessage");
    method.setAccessible(true);
    java.util.concurrent.FutureTask<Map<String, Object>> request = new java.util.concurrent.FutureTask<>(
        () -> Tasks.await((Task<Map<String, Object>>) method.invoke(plugin), 5, TimeUnit.SECONDS));
    new Thread(request).start();
    return request.get(5, TimeUnit.SECONDS);
  }
  @Test public void foregroundMemoryTapIsDeliveredOnce() {
    FlutterFirebaseMessagingReceiver.notifications.put("message", message());
    assertTrue(plugin.onNewIntent(tap));
    assertTrue(plugin.onNewIntent(tap));
    assertEquals(1, opened.size());
  }
  @Test public void processRestartTapRestoresNotificationAndInitialIsOnce() throws Exception {
    store.storeFirebaseMessage(message());
    assertTrue(plugin.onNewIntent(tap));
    assertTrue(opened.isEmpty()); // No synchronous disk/Keystore work in onNewIntent.
    drain();
    assertEquals(1, opened.size());
    assertEquals("synthetic body", ((Map<?, ?>) opened.get(0).get("notification")).get("body"));
    assertNotNull(initial());
    assertNull(initial());
    assertTrue(plugin.onNewIntent(tap));
    assertEquals(1, opened.size());
  }
  @Test public void coldInitialWithoutOpenEventRestoresOnce() throws Exception {
    store.storeFirebaseMessage(message());
    Map<String, Object> restored = initial();
    assertEquals("synthetic body", ((Map<?, ?>) restored.get("notification")).get("body"));
    assertNull(initial());
    assertTrue(opened.isEmpty());
  }
  @Test public void unavailableKeyKeepsCiphertextAndDoesNotInventTap() throws Exception {
    store.storeFirebaseMessage(message());
    Map<String, ?> before = prefs.getAll();
    store = new FlutterFirebaseMessagingStore(prefs, new NotificationEnvelope(create -> {
      assertFalse(create);
      throw new java.security.GeneralSecurityException();
    }));
    ReflectionHelpers.setStaticField(FlutterFirebaseMessagingStore.class, "instance", store);
    assertTrue(plugin.onNewIntent(tap));
    drain();
    assertTrue(opened.isEmpty());
    assertNull(initial());
    assertEquals(before, prefs.getAll());
  }
  @Test public void corruptCacheKeepsBytesAndDoesNotInventTap() throws Exception {
    prefs.edit().putString(FlutterFirebaseMessagingStore.SEALED, "corrupt").commit();
    assertTrue(plugin.onNewIntent(tap));
    drain();
    assertTrue(opened.isEmpty());
    assertNull(initial());
    assertEquals("corrupt", prefs.getString(FlutterFirebaseMessagingStore.SEALED, null));
  }
  @Test public void stalledKeyReadTimesOutWithoutConsumingPersistedTap() throws Exception {
    store.storeFirebaseMessage(message());
    Map<String, ?> before = prefs.getAll();
    CountDownLatch started = new CountDownLatch(1), unblock = new CountDownLatch(1);
    store = new FlutterFirebaseMessagingStore(prefs, new NotificationEnvelope(create -> {
      started.countDown();
      if (!unblock.await(5, TimeUnit.SECONDS)) throw new IllegalStateException();
      return key;
    }));
    ReflectionHelpers.setStaticField(FlutterFirebaseMessagingStore.class, "instance", store);
    java.lang.reflect.Method method = FlutterFirebaseMessagingPlugin.class.getDeclaredMethod("getInitialMessage");
    method.setAccessible(true);
    Task<?> request = (Task<?>) method.invoke(plugin);
    try {
      assertTrue(started.await(5, TimeUnit.SECONDS));
      Shadows.shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(8));
      assertTrue(request.isComplete());
      assertNull(request.getResult());
    } finally { unblock.countDown(); }
    drain();
    assertEquals(before, prefs.getAll());
    assertNotNull(initial());
  }
}
