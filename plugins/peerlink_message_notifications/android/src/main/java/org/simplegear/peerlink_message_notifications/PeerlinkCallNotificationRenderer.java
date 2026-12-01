// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

package org.simplegear.peerlink_message_notifications;

import android.Manifest;
import android.app.Notification;
import android.app.KeyguardManager;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Person;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;
import android.service.notification.StatusBarNotification;
import org.simplegear.peerlink_storage_protection.ProtectedPreferences;
import java.util.Collections;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

/** Platform callback visibility seam, shared by foreground and headless engines. */
public final class PeerlinkCallNotificationRenderer {
  private static volatile boolean foreground;
  private static String flutterCallId;
  // NotificationManager can publish asynchronously after notify returns.
  // Serialize repeated callbacks against the post, not just the active list.
  private static final Map<String, Long> postedUntil = new LinkedHashMap<>();
  private static final String PREFS = "peerlink_call_notifications";
  private static final String CHANNEL = "peerlink_calls";
  private static final long MAX_RINGING_MS = 30_000L;
  public static final String PRESENT_CALL = "org.simplegear.peerlink.CALL_ALERT_PRESENT";
  public static final String END_CALL_WINDOW = "org.simplegear.peerlink.CALL_ALERT_DISMISS";
  public static final String EXTRA_CALL_ID = "org.simplegear.peerlink.CALL_ID";
  private static final String EXTRA_ALERT_TOKEN = "org.simplegear.peerlink.CALL_ALERT_TOKEN";
  private static final String EXTRA_EXPIRES_AT = "org.simplegear.peerlink.CALL_ALERT_EXPIRY";

  public static final class FullScreenCall {
    public final String callId;
    public final long expiresAt;

    private FullScreenCall(String callId, long expiresAt) {
      this.callId = callId;
      this.expiresAt = expiresAt;
    }
  }
  public static boolean isForeground() { return foreground; }
  public static void markForeground(boolean value) { foreground = value; }

  public static synchronized String show(Context context, Map<?, ?> values) {
    String callId = value(values, "callId");
    String peerId = value(values, "peerId");
    KeyguardManager keyguard = (KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE);
    // A resumed activity can still be behind the keyguard during screen-off.
    if (foreground && (!keyguard.isKeyguardLocked() || flutterCallId != null)) return "foreground";
    if (callId.isEmpty() || peerId.isEmpty()) return "invalid_configuration";
    if (ProtectedPreferences.open(context, "peerlink_access_control")
        .getStringSet("blocked_peers", Collections.emptySet()).contains(peerId)) return "blocked";
    android.content.SharedPreferences prefs = ProtectedPreferences.open(context, PREFS);
    long endedAt = prefs.getLong("ended:" + callId, 0);
    if (endedAt > System.currentTimeMillis() - 120000) return "inactive";
    if (Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
        != PackageManager.PERMISSION_GRANTED) return "permission_denied";
    Object requestedTimeout = values.get("ringingTimeoutMs");
    long timeoutMs = requestedTimeout instanceof Number
        ? Math.min(((Number) requestedTimeout).longValue(), MAX_RINGING_MS) : MAX_RINGING_MS;
    if (timeoutMs <= 0) return "inactive";
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    if (Build.VERSION.SDK_INT >= 24 && !manager.areNotificationsEnabled()) return "permission_denied";
    long now = SystemClock.elapsedRealtime();
    Iterator<Long> expiry = postedUntil.values().iterator();
    while (expiry.hasNext()) {
      if (expiry.next() <= now) expiry.remove();
    }
    if (postedUntil.containsKey(callId) || activeCallAlert(manager, callId) != null) {
      return "already_posted";
    }
    if (Build.VERSION.SDK_INT >= 26) {
      NotificationChannel channel = manager.getNotificationChannel(CHANNEL);
      if (channel == null) {
        channel = new NotificationChannel(CHANNEL, "Звонки", NotificationManager.IMPORTANCE_HIGH);
        channel.setDescription("Входящие звонки PeerLink X");
        channel.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
        manager.createNotificationChannel(channel);
      }
      if (channel.getImportance() == NotificationManager.IMPORTANCE_NONE) {
        return "permission_denied";
      }
    }
    Intent launch = context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
    if (launch == null) return "invalid_configuration";
    launch.setAction(Intent.ACTION_VIEW);
    launch.setData(new Uri.Builder().scheme("peerlink").authority("call")
        .appendQueryParameter("type", "call_invite").appendQueryParameter("callId", callId)
        .appendQueryParameter("callerUserId", peerId).appendQueryParameter("mediaType", value(values, "mediaType")).build());
    launch.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP | Intent.FLAG_ACTIVITY_SINGLE_TOP);
    PendingIntent decline = actionIntent(context, launch, "decline");
    // Android heads-up renders the application label alongside the call title.
    // Keep the title free of the app name to avoid "PeerLink X PeerLink X".
    String title = "video".equals(value(values, "mediaType")) ? "Видеозвонок" : "Аудиовызов";
    String caller = value(values, "callerName");
    int notificationId = callId.hashCode();
    String alertToken = UUID.randomUUID().toString();
    Bundle alertExtras = new Bundle();
    alertExtras.putString(EXTRA_CALL_ID, callId);
    alertExtras.putString(EXTRA_ALERT_TOKEN, alertToken);
    long expiresAt = now + timeoutMs;
    alertExtras.putLong(EXTRA_EXPIRES_AT, expiresAt);
    Intent incoming = new Intent(launch).setAction(PRESENT_CALL)
        .putExtra(EXTRA_ALERT_TOKEN, alertToken);
    PendingIntent presentation = PendingIntent.getActivity(context, notificationId, incoming,
        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    PendingIntent answer = actionIntent(context, incoming, "answer");
    Notification.Builder builder = Build.VERSION.SDK_INT >= 26
        ? new Notification.Builder(context, CHANNEL) : new Notification.Builder(context);
    builder.setSmallIcon(context.getApplicationInfo().icon)
        .setContentTitle(title)
        .setContentText(caller).setCategory(Notification.CATEGORY_CALL)
        .setVisibility(Notification.VISIBILITY_PUBLIC).setPriority(Notification.PRIORITY_MAX)
        .setOngoing(true).setAutoCancel(false)
        .setContentIntent(presentation).setFullScreenIntent(presentation, true)
        .setOnlyAlertOnce(true).addExtras(alertExtras);
    if (Build.VERSION.SDK_INT >= 31) {
      // CallStyle keeps the system answer/decline controls in the heads-up view.
      // The display label preserves our call title; caller metadata is the text below.
      builder.setStyle(Notification.CallStyle.forIncomingCall(
          new Person.Builder().setName(title).build(), decline, answer)
          .setIsVideo("video".equals(value(values, "mediaType"))));
    } else {
      builder.addAction(new Notification.Action.Builder(
          android.R.drawable.ic_menu_close_clear_cancel, "Отклонить", decline).build());
      builder.addAction(new Notification.Action.Builder(
          android.R.drawable.sym_action_call, "Ответить", answer).build());
    }
    if (Build.VERSION.SDK_INT >= 26) builder.setTimeoutAfter(timeoutMs);
    Set<String> ids = new HashSet<>(prefs.getStringSet("ids", Collections.emptySet()));
    String currentId = Integer.toString(callId.hashCode());
    ids.add(currentId);
    while (ids.size() > 64) {
      String old = null;
      for (String id : ids) { if (!id.equals(currentId)) { old = id; break; } }
      if (old == null) break;
      try { dismiss(manager, Integer.parseInt(old)); } catch (NumberFormatException ignored) {
        // Remove corrupt legacy bookkeeping without touching other alerts.
      }
      ids.remove(old);
    }
    prefs.edit().putStringSet("ids", ids).apply();
    manager.notify(notificationId, builder.build());
    postedUntil.put(callId, expiresAt);
    if (postedUntil.size() > 64) postedUntil.remove(postedUntil.keySet().iterator().next());
    return Build.VERSION.SDK_INT >= 34 && !manager.canUseFullScreenIntent()
        ? "heads_up_only" : "posted";
  }

  /** An exported launcher may show a locked window only for its live system alert. */
  public static synchronized FullScreenCall admitFullScreenCall(Context context, Intent intent) {
    if (intent == null || !PRESENT_CALL.equals(intent.getAction())) return null;
    Uri uri = intent.getData();
    String token = intent.getStringExtra(EXTRA_ALERT_TOKEN);
    if (uri == null || !"peerlink".equals(uri.getScheme()) || !"call".equals(uri.getHost())
        || token == null || token.length() != 36) return null;
    String callId = uri.getQueryParameter("callId");
    if (callId == null || callId.isEmpty()) return null;
    NotificationManager manager = context.getSystemService(NotificationManager.class);
    Notification alert = activeCallAlert(manager, callId);
    if (alert == null || !token.equals(alert.extras.getString(EXTRA_ALERT_TOKEN))) return null;
    return new FullScreenCall(callId, alert.extras.getLong(EXTRA_EXPIRES_AT));
  }

  private static Notification activeCallAlert(NotificationManager manager, String callId) {
    for (StatusBarNotification item : manager.getActiveNotifications()) {
      Notification alert = item.getNotification();
      if (item.getId() != callId.hashCode() || !Notification.CATEGORY_CALL.equals(alert.category)
          || alert.extras == null || !callId.equals(alert.extras.getString(EXTRA_CALL_ID))) continue;
      long remaining = alert.extras.getLong(EXTRA_EXPIRES_AT) - SystemClock.elapsedRealtime();
      if (remaining > 0 && remaining <= MAX_RINGING_MS) return alert;
    }
    return null;
  }

  public static synchronized void showFlutterCall(Context context, String callId) {
    flutterCallId = callId;
    dismiss(context.getSystemService(NotificationManager.class), callId.hashCode());
  }

  public static synchronized void clearFlutterCall(String callId) {
    if (callId.equals(flutterCallId)) flutterCallId = null;
  }

  public static synchronized void cancel(Context context, String callId) {
    cancel(context, callId, true);
  }

  static synchronized void cancel(Context context, String callId, boolean endWindow) {
    if (callId.isEmpty()) return;
    postedUntil.remove(callId);
    // Dismissal by known ID does not require readable optional bookkeeping.
    dismiss(context.getSystemService(NotificationManager.class), callId.hashCode());
    if (endWindow) {
      context.sendBroadcast(new Intent(END_CALL_WINDOW)
          .setPackage(context.getPackageName()).putExtra(EXTRA_CALL_ID, callId));
    }
    android.content.SharedPreferences prefs = ProtectedPreferences.open(context, PREFS);
    android.content.SharedPreferences.Editor edit = prefs.edit();
    long oldest = System.currentTimeMillis();
    String oldestKey = null;
    int count = 0;
    for (Map.Entry<String, ?> entry : prefs.getAll().entrySet()) {
      if (!entry.getKey().startsWith("ended:") || !(entry.getValue() instanceof Long)) continue;
      long at = (Long) entry.getValue();
      if (at < System.currentTimeMillis() - 120000) edit.remove(entry.getKey());
      else { count++; if (at <= oldest) { oldest = at; oldestKey = entry.getKey(); } }
    }
    if (count >= 64 && oldestKey != null) edit.remove(oldestKey);
    Set<String> ids = new HashSet<>(prefs.getStringSet("ids", Collections.emptySet()));
    ids.remove(Integer.toString(callId.hashCode()));
    edit.putStringSet("ids", ids).putLong("ended:" + callId, System.currentTimeMillis()).apply();
  }

  public static synchronized void cancelAll(Context context) {
    android.content.SharedPreferences prefs = ProtectedPreferences.open(context, PREFS);
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    postedUntil.clear();
    for (String id : prefs.getStringSet("ids", Collections.emptySet())) {
      try { dismiss(manager, Integer.parseInt(id)); } catch (NumberFormatException ignored) {
        // Corrupt legacy metadata must not cancel an unrelated notification.
      }
    }
    prefs.edit().remove("ids").apply();
  }

  private static void dismiss(NotificationManager manager, int notificationId) {
    manager.cancel(notificationId);
  }

  private static String value(Map<?, ?> values, String key) {
    Object value = values.get(key);
    return value instanceof String ? ((String) value).trim() : "";
  }

  private static PendingIntent actionIntent(Context context, Intent launch, String action) {
    Intent intent = new Intent(launch);
    intent.setData(launch.getData().buildUpon().appendQueryParameter("callAction", action).build());
    if ("decline".equals(action)) {
      intent.setComponent(new android.content.ComponentName(context, PeerlinkCallDeclineReceiver.class));
      intent.setFlags(0);
      return PendingIntent.getBroadcast(context, 0, intent,
          PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }
    // URI identity distinguishes body/answer/decline even when request codes collide.
    return PendingIntent.getActivity(context, 0, intent,
        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
  }
}
