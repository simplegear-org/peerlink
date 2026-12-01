// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import android.app.job.JobInfo;
import android.app.job.JobParameters;
import android.app.job.JobScheduler;
import android.app.job.JobService;
import android.content.ComponentName;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import org.simplegear.peerlink_storage_protection.ProtectedPreferences;
import org.json.JSONArray;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import io.flutter.FlutterInjector;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.dart.DartExecutor;
import io.flutter.embedding.engine.loader.FlutterLoader;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.embedding.engine.plugins.FlutterPlugin;

/** Bounded notification-action engine. No Activity, node, signaling or WebRTC. */
public final class PeerlinkCallDeclineJob extends JobService {
  private static final int JOB_ID = 0x504C44;
  private static final String PREFS = "peerlink_call_decline_actions";
  private static final String STATE_PENDING = "pending";
  private static final String STATE_FOREGROUND_CLAIMED = "foreground_claimed";
  private static final long ACTION_TTL_MS = 120000L;
  private static final long FOREGROUND_LEASE_MS = 5000L;
  private static final long RETRY_DELAY_MS = 10000L;
  private final Handler handler = new Handler(Looper.getMainLooper());
  private FlutterEngine engine;
  private MethodChannel channel;
  private JobParameters parameters;
  private List<Map<String, Object>> actions;
  private boolean ownsMessagingRuntime;
  private final Runnable deadline = () -> finish(true);

  private static SharedPreferences prefs(Context context) {
    return ProtectedPreferences.open(context, PREFS);
  }

  private static JSONArray load(Context context) {
    try {
      return new JSONArray(prefs(context).getString("pending", "[]"));
    } catch (org.json.JSONException error) {
      // Never overwrite an unreadable durable queue with an empty projection.
      throw new IllegalStateException("Native action queue unavailable");
    }
  }

  private static boolean save(Context context, JSONArray queue) {
    return prefs(context).edit().putString("pending", queue.toString()).commit();
  }

  private static boolean expired(JSONObject action, long now) {
    return action == null
        || now - action.optLong("at") > ACTION_TTL_MS
        || action.optInt("attempts") >= 3;
  }

  static synchronized boolean enqueue(Context context, String peerId, String callId) {
    long now = System.currentTimeMillis();
    JSONArray loaded = load(context), queue = new JSONArray();
    boolean found = false;
    for (int i = 0; i < loaded.length(); i++) {
      JSONObject action = loaded.optJSONObject(i);
      if (expired(action, now)) continue;
      if (callId.equals(action.optString("callId"))) found = true;
      queue.put(action);
    }
    if (found) return save(context, queue);
    if (queue.length() >= 64) return false;

    JSONObject action = new JSONObject();
    try {
      action.put("peerId", peerId)
          .put("callId", callId)
          .put("at", now)
          .put("attempts", 0)
          .put("state", STATE_PENDING)
          .put("leaseUntil", 0L);
      queue.put(action);
      return save(context, queue);
    } catch (org.json.JSONException error) {
      Log.w("PeerLinkCallAction", "Cannot enqueue decline action");
      return false;
    }
  }

  /**
   * Atomically gives foreground Dart exclusive ownership for a bounded lease.
   * Expired foreground claims are first returned to pending.
   */
  static synchronized boolean claimForeground(Context context, String callId) {
    if (PeerlinkMessageNotificationsPlugin.isCallDeclineJobMessagingRuntimeActive()) return false;
    long now = System.currentTimeMillis();
    JSONArray loaded = load(context), queue = new JSONArray();
    boolean claimed = false;
    for (int i = 0; i < loaded.length(); i++) {
      JSONObject action = loaded.optJSONObject(i);
      if (expired(action, now)) continue;
      normalizeExpiredLease(action, now);
      if (callId.equals(action.optString("callId"))
          && STATE_PENDING.equals(action.optString("state", STATE_PENDING))) {
        try {
          action.put("state", STATE_FOREGROUND_CLAIMED)
              .put("leaseUntil", now + FOREGROUND_LEASE_MS);
          claimed = true;
        } catch (org.json.JSONException error) {
          Log.w("PeerLinkCallAction", "Cannot claim foreground decline action");
        }
      }
      queue.put(action);
    }
    return save(context, queue) && claimed;
  }

  /** Releases a failed foreground claim so Job fallback becomes eligible now. */
  static synchronized void releaseForeground(Context context, String callId) {
    long now = System.currentTimeMillis();
    JSONArray loaded = load(context), queue = new JSONArray();
    for (int i = 0; i < loaded.length(); i++) {
      JSONObject action = loaded.optJSONObject(i);
      if (expired(action, now)) continue;
      if (callId.equals(action.optString("callId"))
          && STATE_FOREGROUND_CLAIMED.equals(action.optString("state"))) {
        try {
          action.put("state", STATE_PENDING).put("leaseUntil", 0L);
        } catch (org.json.JSONException error) {
          Log.w("PeerLinkCallAction", "Cannot release foreground decline action");
        }
      }
      queue.put(action);
    }
    if (!save(context, queue)) {
      throw new IllegalStateException("Cannot persist foreground decline release");
    }
  }

  private static void normalizeExpiredLease(JSONObject action, long now) {
    if (STATE_FOREGROUND_CLAIMED.equals(action.optString("state"))
        && action.optLong("leaseUntil", 0L) <= now) {
      try {
        action.put("state", STATE_PENDING).put("leaseUntil", 0L);
      } catch (org.json.JSONException error) {
        Log.w("PeerLinkCallAction", "Cannot expire foreground decline lease");
      }
    }
  }

  /** Job claims only pending actions; an unexpired foreground lease is exclusive. */
  private static synchronized List<Map<String, Object>> pending(Context context) {
    long now = System.currentTimeMillis();
    JSONArray queue = load(context), kept = new JSONArray();
    List<Map<String, Object>> actions = new ArrayList<>();
    for (int i = 0; i < queue.length(); i++) {
      JSONObject action = queue.optJSONObject(i);
      if (expired(action, now)) continue;
      normalizeExpiredLease(action, now);
      if (!STATE_PENDING.equals(action.optString("state", STATE_PENDING))) {
        kept.put(action);
        continue;
      }
      try {
        action.put("attempts", action.optInt("attempts") + 1);
      } catch (org.json.JSONException error) {
        Log.w("PeerLinkCallAction", "Cannot increment decline attempt");
        continue;
      }
      kept.put(action);
      Map<String, Object> value = new HashMap<>();
      value.put("peerId", action.optString("peerId"));
      value.put("callId", action.optString("callId"));
      value.put("attempt", action.optInt("attempts"));
      actions.add(value);
    }
    if (!save(context, kept)) {
      throw new IllegalStateException("Cannot persist action attempts");
    }
    return actions;
  }

  static synchronized void handoffPendingToForeground(Context context) {
    if (!PeerlinkMessageNotificationsPlugin.isForegroundMessagingRuntimeActive()
        || !PeerlinkMessageNotificationsPlugin.hasDeclineListener()) {
      return;
    }
    long now = System.currentTimeMillis();
    JSONArray loaded = load(context), kept = new JSONArray();
    List<Map<String, String>> candidates = new ArrayList<>();
    for (int i = 0; i < loaded.length(); i++) {
      JSONObject action = loaded.optJSONObject(i);
      if (expired(action, now)) continue;
      normalizeExpiredLease(action, now);
      kept.put(action);
      if (STATE_PENDING.equals(action.optString("state", STATE_PENDING))) {
        Map<String, String> candidate = new HashMap<>();
        candidate.put("peerId", action.optString("peerId"));
        candidate.put("callId", action.optString("callId"));
        candidates.add(candidate);
      }
    }
    if (!save(context, kept)) {
      Log.w("PeerLinkCallAction", "Cannot compact pending decline queue");
      return;
    }
    for (Map<String, String> candidate : candidates) {
      String peerId = candidate.get("peerId");
      String callId = candidate.get("callId");
      if (peerId == null || callId == null || peerId.isEmpty() || callId.isEmpty()) {
        continue;
      }
      if (!claimForeground(context, callId)) continue;
      if (!PeerlinkMessageNotificationsPlugin.notifyDecline(peerId, callId)) {
        releaseForeground(context, callId);
      }
    }
  }

  static synchronized void ack(Context context, String callId) {
    JSONArray queue = load(context), kept = new JSONArray();
    for (int i = 0; i < queue.length(); i++) {
      JSONObject action = queue.optJSONObject(i);
      if (action != null && !callId.equals(action.optString("callId"))) {
        kept.put(action);
      }
    }
    if (!save(context, kept)) {
      throw new IllegalStateException("Cannot persist action acknowledgement");
    }
  }

  static synchronized void schedule(Context context, boolean retry) {
    JSONArray queue = load(context);
    long now = System.currentTimeMillis();
    long earliestDue = Long.MAX_VALUE;
    boolean available = false;
    for (int i = 0; i < queue.length(); i++) {
      JSONObject action = queue.optJSONObject(i);
      if (expired(action, now)) continue;
      available = true;
      long due = now;
      if (STATE_FOREGROUND_CLAIMED.equals(action.optString("state"))) {
        due = Math.max(now, action.optLong("leaseUntil", now));
      }
      earliestDue = Math.min(earliestDue, due);
    }
    if (!available) return;

    long delay = Math.max(0L, earliestDue - now);
    if (retry) delay = Math.max(delay, RETRY_DELAY_MS);

    JobInfo.Builder builder = new JobInfo.Builder(
        JOB_ID, new ComponentName(context, PeerlinkCallDeclineJob.class));
    builder.setMinimumLatency(delay);

    if (((JobScheduler) context.getSystemService(JOB_SCHEDULER_SERVICE))
        .schedule(builder.build()) != JobScheduler.RESULT_SUCCESS) {
      Log.w("PeerLinkCallAction", "Action job scheduling deferred");
    }
  }

  @Override public boolean onStartJob(JobParameters params) {
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(this)) return false;
    parameters = params;
    Log.i("PeerLinkCallAction", "job:start");
    if (!PeerlinkMessageNotificationsPlugin.tryAcquireCallDeclineJobMessagingRuntime()) {
      Log.i("PeerLinkCallAction", "job:deferred foreground messaging runtime active");
      handler.post(this::finishBlockedByForegroundRuntime);
      return true;
    }
    ownsMessagingRuntime = true;
    handler.postDelayed(deadline, 25000);
    NativeActionWork.submit(() -> {
      List<Map<String, Object>> loaded = pending(this);
      handler.post(() -> {
        if (parameters == params) startEngine(loaded);
      });
    }, () -> handler.post(() -> {
      if (parameters == params) finish(true);
    }));
    return true;
  }

  private void startEngine(List<Map<String, Object>> loaded) {
    try {
      actions = loaded;
      if (actions.isEmpty()) {
        handler.post(() -> finish(false));
        return;
      }
      FlutterLoader loader = FlutterInjector.instance().flutterLoader();
      loader.startInitialization(getApplicationContext());
      loader.ensureInitializationComplete(getApplicationContext(), null);
      // Auto-registration would attach WebRTC and replace its process-global
      // audio manager. A decline engine needs only identity/storage and paths.
      engine = new FlutterEngine(getApplicationContext(), null, false);
      engine.getPlugins().add(
          new org.simplegear.peerlink_storage_protection.PeerlinkStorageProtectionPlugin());
      registerStoragePlugin("com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin");
      registerStoragePlugin("com.github.dart_lang.jni.JniPlugin");
      registerStoragePlugin("com.github.dart_lang.jni_flutter.JniFlutterPlugin");
      channel = new MethodChannel(
          engine.getDartExecutor().getBinaryMessenger(),
          "peerlink/android_call_decline_job",
          io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
          engine.getDartExecutor().getBinaryMessenger().makeBackgroundTaskQueue());
      channel.setMethodCallHandler((call, result) -> {
        try {
          if ("pending".equals(call.method)) {
            result.success(actions);
          } else if ("ack".equals(call.method)) {
            ack(this, (String) call.arguments);
            result.success(null);
          } else if ("finish".equals(call.method)) {
            result.success(null);
            handler.post(() -> finish(Boolean.TRUE.equals(call.arguments)));
          } else {
            result.notImplemented();
          }
        } catch (RuntimeException error) {
          result.error("call_action_failed", error.getClass().getSimpleName(), null);
        }
      });
      engine.getDartExecutor().executeDartEntrypoint(
          new DartExecutor.DartEntrypoint(
              loader.findAppBundlePath(),
              "androidCallNotificationActionBackgroundEntrypoint"));
    } catch (RuntimeException error) {
      Log.w("PeerLinkCallAction", "Background action engine unavailable");
      handler.post(() -> finish(true));
    }
  }

  private void registerStoragePlugin(String className) {
    try {
      engine.getPlugins().add((FlutterPlugin) Class.forName(className)
          .getDeclaredConstructor().newInstance());
    } catch (ReflectiveOperationException error) {
      throw new IllegalStateException("Required storage plugin unavailable", error);
    }
  }

  private void cleanup() {
    handler.removeCallbacks(deadline);
    actions = null;
    if (channel != null) {
      channel.setMethodCallHandler(null);
      channel = null;
    }
    try {
      if (engine != null) engine.destroy();
    } catch (RuntimeException failure) {
      Log.w("PeerLinkCallAction", "Action engine cleanup unavailable");
    } finally {
      engine = null;
      if (ownsMessagingRuntime) {
        ownsMessagingRuntime = false;
        PeerlinkMessageNotificationsPlugin.releaseCallDeclineJobMessagingRuntime();
      }
    }
  }

  private void finishBlockedByForegroundRuntime() {
    JobParameters current = parameters;
    if (current == null) return;
    parameters = null;
    cleanup();
    jobFinished(current, true);
  }

  private void finish(boolean retry) {
    JobParameters current = parameters;
    if (current == null) return;
    parameters = null;
    cleanup();
    Log.i("PeerLinkCallAction", retry ? "job:retry" : "job:complete");
    jobFinished(current, false);
    scheduleSafely(retry);
  }

  @Override public boolean onStopJob(JobParameters params) {
    parameters = null;
    cleanup();
    scheduleSafely(true);
    return false;
  }

  private void scheduleSafely(boolean retry) {
    // Do not ask JobScheduler for unlimited retries against unreadable storage.
    // Preserve ciphertext; foreground startup/listener attachment can retry.
    NativeActionWork.submit(() -> schedule(this, retry), NativeActionWork::warn);
  }
}
