// Copyright 2020 The Chromium Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
// PeerLink: seal bounded notification recovery state; retain upstream tap API.
package io.flutter.plugins.firebase.messaging;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Log;
import com.google.firebase.messaging.RemoteMessage;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public class FlutterFirebaseMessagingStore {
  private static final String PREFERENCES_FILE = "io.flutter.plugins.firebase.messaging";
  static final String SEALED = "sealed_notifications_v1";
  private static final String KEY_NOTIFICATION_IDS = "notification_ids";
  private static final int MAX_SIZE_NOTIFICATIONS = 100;
  private static FlutterFirebaseMessagingStore instance;
  private final NotificationEnvelope envelope;
  private SharedPreferences preferences;
  // SharedPreferences updates memory even after a failed disk commit. Never serve
  // that state as durable until a subsequent synchronous commit succeeds.
  private boolean pendingCommit;

  private FlutterFirebaseMessagingStore() {
    envelope = NotificationEnvelope.androidKeystore();
  }

  FlutterFirebaseMessagingStore(SharedPreferences preferences, NotificationEnvelope envelope) {
    this.preferences = preferences;
    this.envelope = envelope;
  }

  public static synchronized FlutterFirebaseMessagingStore getInstance() {
    if (instance == null) instance = new FlutterFirebaseMessagingStore();
    return instance;
  }

  private SharedPreferences getPreferences() {
    if (preferences == null) {
      preferences = ContextHolder.getApplicationContext()
          .getSharedPreferences(PREFERENCES_FILE, Context.MODE_PRIVATE);
    }
    return preferences;
  }

  /** Called on the existing SDK worker at engine attachment, even without new pushes. */
  public synchronized void prepare() {
    try {
      load();
    } catch (Exception failure) {
      warn();
    }
  }

  public synchronized void storeFirebaseMessage(RemoteMessage remoteMessage) {
    try {
      String id = remoteMessage.getMessageId();
      if (id == null || id.isEmpty()) return;
      LinkedHashMap<String, JSONObject> messages = load();
      JSONObject message = new JSONObject(FlutterFirebaseMessagingUtils.remoteMessageToMap(remoteMessage));
      validateMessage(id, message);
      messages.remove(id);
      messages.put(id, message);
      while (messages.size() > MAX_SIZE_NOTIFICATIONS) {
        messages.remove(messages.keySet().iterator().next());
      }
      persist(messages, !getPreferences().contains(SEALED));
    } catch (Exception failure) {
      // Push is an accelerator. A failed tap cache must not suppress live delivery.
      warn();
    }
  }

  public synchronized Map<String, Object> getFirebaseMessageMap(String remoteMessageId) {
    try {
      JSONObject message = load().get(remoteMessageId);
      if (message == null) return null;
      Map<String, Object> result = new HashMap<>(1);
      Map<String, Object> value = jsonObjectToMap(message);
      value.put("to", remoteMessageId);
      result.put("message", value);
      return result;
    } catch (Exception failure) {
      warn();
      return null;
    }
  }

  public synchronized void removeFirebaseMessage(String remoteMessageId) {
    try {
      LinkedHashMap<String, JSONObject> messages = load();
      if (messages.remove(remoteMessageId) != null) persist(messages, false);
    } catch (Exception failure) {
      warn();
    }
  }

  private LinkedHashMap<String, JSONObject> load() throws Exception {
    Map<String, ?> values = getPreferences().getAll();
    if (pendingCommit) {
      SharedPreferences.Editor retry = getPreferences().edit();
      // A new edit with the same value forces a write after failed commit().
      retry.putString(SEALED, getPreferences().getString(SEALED, null));
      if (!retry.commit()) throw new IllegalStateException("Notification persistence unavailable");
      pendingCommit = false;
    }
    LinkedHashMap<String, JSONObject> messages = new LinkedHashMap<>();
    if (values.containsKey(SEALED)) {
      if (values.size() != 1 || !(values.get(SEALED) instanceof String)) {
        throw new JSONException("Notification store shape invalid");
      }
      JSONArray records = new JSONArray(envelope.open((String) values.get(SEALED)));
      if (records.length() > MAX_SIZE_NOTIFICATIONS) throw new JSONException("Notification count limit");
      for (int i = 0; i < records.length(); i++) {
        JSONObject record = records.getJSONObject(i);
        String id = record.getString("id");
        JSONObject message = record.getJSONObject("message");
        validateMessage(id, message);
        if (messages.put(id, message) != null) throw new JSONException("Duplicate notification");
      }
      return messages;
    }
    if (values.isEmpty()) return messages;
    if (values.size() > MAX_SIZE_NOTIFICATIONS + 1) throw new JSONException("Notification count limit");
    int bytes = 0;
    // Retain the upstream index's ordering; recover orphaned SDK-owned entries
    // after it, rather than silently discarding historical tap payloads.
    Object ids = values.get(KEY_NOTIFICATION_IDS);
    if (ids != null && !(ids instanceof String)) throw new JSONException("Notification index invalid");
    if (ids != null) {
      if (((String) ids).length() > NotificationEnvelope.MAX_BYTES) throw new JSONException("Notification index limit");
      for (String id : ((String) ids).split(",")) {
        if (!id.isEmpty() && values.containsKey(id)) messages.put(id, null);
      }
    }
    for (Map.Entry<String, ?> entry : values.entrySet()) {
      if (KEY_NOTIFICATION_IDS.equals(entry.getKey())) continue;
      if (!(entry.getValue() instanceof String)) throw new JSONException("Notification record invalid");
      String text = (String) entry.getValue();
      bytes += text.getBytes(StandardCharsets.UTF_8).length;
      if (bytes > NotificationEnvelope.MAX_BYTES) throw new JSONException("Notification size limit");
      JSONObject message = new JSONObject(text);
      validateMessage(entry.getKey(), message);
      messages.put(entry.getKey(), message);
    }
    if (messages.size() > MAX_SIZE_NOTIFICATIONS) throw new JSONException("Notification count limit");
    persist(messages, true);
    return messages;
  }

  private static void validateMessage(String id, JSONObject message) throws JSONException {
    if (id.isEmpty() || id.length() > 1024 || !id.equals(message.getString("messageId"))) {
      throw new JSONException("Notification identity invalid");
    }
  }

  private void persist(LinkedHashMap<String, JSONObject> messages, boolean allowCreate) throws Exception {
    JSONArray records = new JSONArray();
    for (Map.Entry<String, JSONObject> entry : messages.entrySet()) {
      records.put(new JSONObject().put("id", entry.getKey()).put("message", entry.getValue()));
    }
    String clear = records.toString();
    String sealed = envelope.seal(clear, allowCreate);
    if (!clear.equals(envelope.open(sealed))) throw new IllegalStateException("Notification validation failed");
    pendingCommit = true;
    // This file is exclusively owned by the SDK. load() rejects unrecognized
    // legacy records before this atomic replacement is allowed.
    if (!getPreferences().edit().clear().putString(SEALED, sealed).commit()) {
      throw new IllegalStateException("Notification persistence unavailable");
    }
    pendingCommit = false;
  }

  private static void warn() {
    Log.w("FLTFireMsgStore", "notification persistence unavailable");
  }

  private Map<String, Object> jsonObjectToMap(JSONObject jsonObject) throws JSONException {
    Map<String, Object> map = new HashMap<>();
    Iterator<String> keys = jsonObject.keys();
    while (keys.hasNext()) {
      String key = keys.next();
      Object value = jsonObject.get(key);
      if (value instanceof JSONArray) value = jsonArrayToList((JSONArray) value);
      else if (value instanceof JSONObject) value = jsonObjectToMap((JSONObject) value);
      map.put(key, value);
    }
    return map;
  }

  public List<Object> jsonArrayToList(JSONArray array) throws JSONException {
    List<Object> list = new ArrayList<>();
    for (int i = 0; i < array.length(); i++) {
      Object value = array.get(i);
      if (value instanceof JSONArray) value = jsonArrayToList((JSONArray) value);
      else if (value instanceof JSONObject) value = jsonObjectToMap((JSONObject) value);
      list.add(value);
    }
    return list;
  }
}
