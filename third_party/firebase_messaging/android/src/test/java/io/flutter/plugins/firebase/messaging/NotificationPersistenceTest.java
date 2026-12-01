// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import static org.junit.Assert.*;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Bundle;
import com.google.firebase.messaging.RemoteMessage;
import java.lang.reflect.Proxy;
import java.security.GeneralSecurityException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import org.json.JSONObject;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class NotificationPersistenceTest {
  private SharedPreferences prefs;
  private NotificationEnvelope envelope;
  private SecretKey key;
  private FlutterFirebaseMessagingStore store;

  @Before public void setup() throws Exception {
    prefs = RuntimeEnvironment.getApplication().getSharedPreferences("fixture", Context.MODE_PRIVATE);
    prefs.edit().clear().commit();
    KeyGenerator generator = KeyGenerator.getInstance("AES");
    generator.init(256);
    key = generator.generateKey();
    envelope = new NotificationEnvelope(allowCreate -> key);
    store = new FlutterFirebaseMessagingStore(prefs, envelope);
  }

  private RemoteMessage message(String id) {
    Bundle data = new Bundle();
    data.putString("google.message_id", id);
    data.putString("gcm.n.e", "1");
    data.putString("gcm.n.title", "PRIVATE_TITLE_CANARY");
    data.putString("gcm.n.body", "PRIVATE_BODY_CANARY");
    data.putString("fromPeerId", "PRIVATE_PEER_CANARY");
    data.putString("relay", "PRIVATE_RELAY_CANARY");
    return new RemoteMessage(data);
  }

  private void legacy(String id) {
    prefs.edit().putString(id,
        new JSONObject(FlutterFirebaseMessagingUtils.remoteMessageToMap(message(id))).toString())
        .putString("notification_ids", id + ",").commit();
  }

  private void assertOpaque() {
    assertEquals(Collections.singleton(FlutterFirebaseMessagingStore.SEALED), prefs.getAll().keySet());
    String disk = prefs.getAll().toString();
    assertFalse(disk.contains("PRIVATE_"));
    assertFalse(disk.contains("messageId"));
    assertFalse(disk.contains("fromPeerId"));
    assertFalse(disk.contains("notification_ids"));
  }

  @Test public void restartRetainsFullTapPayloadAndRemoval() {
    store.storeFirebaseMessage(message("PRIVATE_ID_CANARY"));
    assertOpaque();
    FlutterFirebaseMessagingStore reopened = new FlutterFirebaseMessagingStore(prefs, envelope);
    Map<?, ?> restored = (Map<?, ?>) reopened.getFirebaseMessageMap("PRIVATE_ID_CANARY").get("message");
    assertEquals("PRIVATE_ID_CANARY", restored.get("to"));
    assertEquals("PRIVATE_PEER_CANARY", ((Map<?, ?>) restored.get("data")).get("fromPeerId"));
    assertEquals("PRIVATE_BODY_CANARY", ((Map<?, ?>) restored.get("notification")).get("body"));
    reopened.removeFirebaseMessage("PRIVATE_ID_CANARY");
    assertNull(new FlutterFirebaseMessagingStore(prefs, envelope).getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    assertOpaque();
  }

  @Test public void migratesOnStartupWithoutNewPush() {
    legacy("PRIVATE_ID_CANARY");
    store.prepare();
    assertOpaque();
    assertNotNull(new FlutterFirebaseMessagingStore(prefs, envelope).getFirebaseMessageMap("PRIVATE_ID_CANARY"));
  }

  @Test public void migratesOrphanPayloadMissingFromOldIndex() {
    legacy("PRIVATE_ID_CANARY");
    prefs.edit().putString("notification_ids", "missing,").commit();
    store.prepare();
    assertOpaque();
    assertNotNull(store.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
  }

  @Test public void migrationFailurePreservesAllLegacyBytes() {
    legacy("PRIVATE_ID_CANARY");
    Map<String, ?> before = prefs.getAll();
    NotificationEnvelope unavailable = new NotificationEnvelope(create -> { throw new GeneralSecurityException(); });
    new FlutterFirebaseMessagingStore(prefs, unavailable).prepare();
    assertEquals(before, prefs.getAll());
    store.prepare();
    assertOpaque();
  }

  @Test public void unknownHistoricalRecordBlocksDestructiveMigration() {
    legacy("PRIVATE_ID_CANARY");
    prefs.edit().putString("unknown", "{\"unknown\":true}").commit();
    Map<String, ?> before = prefs.getAll();
    store.prepare();
    store.storeFirebaseMessage(message("next"));
    assertEquals(before, prefs.getAll());
  }

  @Test public void missingKeyDoesNotGenerateReplacementOrOverwriteCiphertext() {
    store.storeFirebaseMessage(message("PRIVATE_ID_CANARY"));
    Map<String, ?> before = prefs.getAll();
    AtomicInteger creations = new AtomicInteger();
    NotificationEnvelope missing = new NotificationEnvelope(create -> {
      if (create) creations.incrementAndGet();
      throw new GeneralSecurityException();
    });
    FlutterFirebaseMessagingStore broken = new FlutterFirebaseMessagingStore(prefs, missing);
    assertNull(broken.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    broken.storeFirebaseMessage(message("next"));
    broken.removeFirebaseMessage("PRIVATE_ID_CANARY");
    assertEquals(0, creations.get());
    assertEquals(before, prefs.getAll());
  }

  @Test public void corruptionAndWrongKeyFailClosed() throws Exception {
    store.storeFirebaseMessage(message("PRIVATE_ID_CANARY"));
    String saved = prefs.getString(FlutterFirebaseMessagingStore.SEALED, "");
    String corrupt = saved.substring(0, 10) + (saved.charAt(10) == 'A' ? "B" : "A") + saved.substring(11);
    prefs.edit().putString(FlutterFirebaseMessagingStore.SEALED, corrupt).commit();
    assertNull(store.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    store.storeFirebaseMessage(message("next"));
    assertEquals(corrupt, prefs.getString(FlutterFirebaseMessagingStore.SEALED, ""));
    prefs.edit().putString(FlutterFirebaseMessagingStore.SEALED, saved).commit();
    key = KeyGenerator.getInstance("AES").generateKey();
    assertNull(store.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    assertEquals(saved, prefs.getString(FlutterFirebaseMessagingStore.SEALED, ""));
  }

  @Test public void nonceChangesForIdenticalPayload() throws Exception {
    String a = envelope.seal("same", true);
    String b = envelope.seal("same", false);
    assertNotEquals(a, b);
    assertEquals("same", envelope.open(a));
    assertEquals("same", envelope.open(b));
  }

  @Test public void rejectsInvalidVersionTruncationAndOversize() throws Exception {
    String valid = envelope.seal("same", true);
    for (String invalid : new String[] {"v2:" + valid.substring(3), "v1:AA==", valid.substring(0, valid.length() - 5)}) {
      assertThrows(Exception.class, () -> envelope.open(invalid));
    }
    assertThrows(Exception.class, () -> envelope.seal("x".repeat(NotificationEnvelope.MAX_BYTES + 1), true));
  }

  @Test public void retainsNewestHundredWithoutDuplicateEviction() {
    for (int i = 0; i < 100; i++) store.storeFirebaseMessage(message("m" + i));
    store.storeFirebaseMessage(message("m0"));
    assertNotNull(store.getFirebaseMessageMap("m1"));
    store.storeFirebaseMessage(message("m100"));
    assertNull(store.getFirebaseMessageMap("m1"));
    assertNotNull(store.getFirebaseMessageMap("m0"));
    assertNotNull(store.getFirebaseMessageMap("m100"));
    assertOpaque();
  }

  @Test public void concurrentWritesDoNotLoseNotifications() throws Exception {
    List<Thread> writers = new ArrayList<>();
    for (int i = 0; i < 20; i++) {
      final int id = i;
      writers.add(new Thread(() -> store.storeFirebaseMessage(message("m" + id))));
    }
    for (Thread writer : writers) writer.start();
    for (Thread writer : writers) writer.join();
    for (int i = 0; i < 20; i++) assertNotNull(store.getFirebaseMessageMap("m" + i));
  }

  @Test public void failedCommitIsRetriedBeforeServingTap() {
    legacy("PRIVATE_ID_CANARY");
    AtomicBoolean fail = new AtomicBoolean(true);
    SharedPreferences faulty = (SharedPreferences) Proxy.newProxyInstance(
        getClass().getClassLoader(), new Class<?>[] {SharedPreferences.class}, (proxy, method, args) -> {
          Object value = method.invoke(prefs, args);
          if (!method.getName().equals("edit")) return value;
          SharedPreferences.Editor real = (SharedPreferences.Editor) value;
          return Proxy.newProxyInstance(getClass().getClassLoader(), new Class<?>[] {SharedPreferences.Editor.class},
              (editorProxy, operation, arguments) -> {
                if (operation.getName().equals("commit") && fail.get()) {
                  real.commit(); // models SharedPreferences' already-updated memory
                  return false;
                }
                Object result = operation.invoke(real, arguments);
                return result == real ? editorProxy : result;
              });
        });
    FlutterFirebaseMessagingStore retrying = new FlutterFirebaseMessagingStore(faulty, envelope);
    assertNull(retrying.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    assertNull(retrying.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    fail.set(false);
    assertNotNull(retrying.getFirebaseMessageMap("PRIVATE_ID_CANARY"));
    assertOpaque();
  }
}
