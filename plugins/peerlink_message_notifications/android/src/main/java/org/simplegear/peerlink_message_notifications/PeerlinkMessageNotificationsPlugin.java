package org.simplegear.peerlink_message_notifications;

import org.simplegear.peerlink_storage_protection.ProtectedPreferences;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Build;
import android.util.Log;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;
import io.flutter.plugin.common.EventChannel;

/** Android notification port, available to foreground and FCM headless engines. */
public final class PeerlinkMessageNotificationsPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
  private static final String CHANNEL = "peerlink/android_message_notifications/methods";
  private static final String MESSAGE_CHANNEL_ID = "peerlink_messages";
  private static final String PREFS_NAME = "peerlink_message_notifications";
  private static final String EXTRA_CHAT_ID = "peerlink.message_notification.chat_id";

  private Context context;
  private MethodChannel channel;
  private MethodChannel calls;
  private PeerlinkCallProximity proximity;
  private EventChannel declineEvents;
  private EventChannel.EventSink declineSink;
  private boolean ownsForegroundRuntime;
  // Native action callback seam. A listener exists only while Dart is
  // actively subscribed to the foreground decline stream.
  private static final java.util.Set<EventChannel.EventSink> DECLINE_LISTENERS =
      new java.util.HashSet<>();
  private static final Object MESSAGING_RUNTIME_OWNERSHIP_LOCK = new Object();
  private static boolean foregroundMessagingRuntimeActive = false;
  private static boolean callDeclineJobMessagingRuntimeActive = false;

  static boolean hasDeclineListener() {
    synchronized (DECLINE_LISTENERS) {
      return !DECLINE_LISTENERS.isEmpty();
    }
  }

  static boolean isForegroundMessagingRuntimeActive() {
    synchronized (MESSAGING_RUNTIME_OWNERSHIP_LOCK) {
      return foregroundMessagingRuntimeActive;
    }
  }

  static boolean tryAcquireForegroundMessagingRuntime() {
    synchronized (MESSAGING_RUNTIME_OWNERSHIP_LOCK) {
      if (foregroundMessagingRuntimeActive || callDeclineJobMessagingRuntimeActive) return false;
      foregroundMessagingRuntimeActive = true;
      return true;
    }
  }

  static void releaseForegroundMessagingRuntime() {
    synchronized (MESSAGING_RUNTIME_OWNERSHIP_LOCK) {
      foregroundMessagingRuntimeActive = false;
    }
  }

  static boolean tryAcquireCallDeclineJobMessagingRuntime() {
    synchronized (MESSAGING_RUNTIME_OWNERSHIP_LOCK) {
      if (foregroundMessagingRuntimeActive || callDeclineJobMessagingRuntimeActive) {
        return false;
      }
      callDeclineJobMessagingRuntimeActive = true;
      return true;
    }
  }

  static void releaseCallDeclineJobMessagingRuntime() {
    synchronized (MESSAGING_RUNTIME_OWNERSHIP_LOCK) {
      callDeclineJobMessagingRuntimeActive = false;
    }
  }

  static boolean isCallDeclineJobMessagingRuntimeActive() {
    synchronized (MESSAGING_RUNTIME_OWNERSHIP_LOCK) {
      return callDeclineJobMessagingRuntimeActive;
    }
  }

  synchronized boolean acquireAttachedForegroundRuntime() {
    if (context == null) return false;
    if (!ownsForegroundRuntime) ownsForegroundRuntime = tryAcquireForegroundMessagingRuntime();
    return ownsForegroundRuntime;
  }

  private synchronized void releaseAttachedForegroundRuntime() {
    if (!ownsForegroundRuntime) return;
    ownsForegroundRuntime = false;
    releaseForegroundMessagingRuntime();
    Context appContext = context;
    NativeActionWork.submit(
        () -> PeerlinkCallDeclineJob.schedule(appContext, false), NativeActionWork::warn);
  }

  /**
   * Delivers the action to currently subscribed Dart runtimes.
   *
   * The return value is only a handoff indication. The durable queue is not
   * removed until Dart calls ackNotificationDecline after reject completes.
   */
  static boolean notifyDecline(String peerId, String callId) {
    if (android.os.Looper.myLooper() != android.os.Looper.getMainLooper()) {
      // EventChannel delivery belongs to Flutter's platform thread. If the
      // listener disappears, the durable action remains for lease-expiry retry.
      return new android.os.Handler(android.os.Looper.getMainLooper()).post(
          () -> notifyDecline(peerId, callId));
    }
    java.util.Map<String, String> action = new java.util.HashMap<>();
    action.put("peerId", peerId);
    action.put("callId", callId);
    java.util.List<EventChannel.EventSink> listeners;
    synchronized (DECLINE_LISTENERS) {
      if (DECLINE_LISTENERS.isEmpty()) return false;
      listeners = new java.util.ArrayList<>(DECLINE_LISTENERS);
    }
    boolean delivered = false;
    for (EventChannel.EventSink sink : listeners) {
      try {
        sink.success(action);
        delivered = true;
      } catch (RuntimeException error) {
        Log.w("PeerLinkCallAction", "Foreground decline handoff failed");
        // The durable Job fallback remains queued until an explicit ACK.
      }
    }
    return delivered;
  }

  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {
    context = binding.getApplicationContext();
    proximity = new PeerlinkCallProximity(context, binding.getBinaryMessenger());
    channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
    channel.setMethodCallHandler(this);
    calls = new MethodChannel(binding.getBinaryMessenger(), "peerlink/android_call_notifications/methods",
        StandardMethodCodec.INSTANCE, binding.getBinaryMessenger().makeBackgroundTaskQueue());
    calls.setMethodCallHandler(this);
    declineEvents = new EventChannel(binding.getBinaryMessenger(), "peerlink/android_call_notifications/declines");
    declineEvents.setStreamHandler(new EventChannel.StreamHandler() {
      @Override public void onListen(Object arguments, EventChannel.EventSink sink) {
        synchronized (DECLINE_LISTENERS) {
          if (declineSink != null) DECLINE_LISTENERS.remove(declineSink);
          declineSink = sink;
          DECLINE_LISTENERS.add(sink);
        }
        if (isForegroundMessagingRuntimeActive()) {
          Context appContext = context;
          NativeActionWork.submit(
              () -> PeerlinkCallDeclineJob.handoffPendingToForeground(appContext),
              NativeActionWork::warn);
        }
      }
      @Override public void onCancel(Object arguments) {
        synchronized (DECLINE_LISTENERS) {
          if (declineSink != null) DECLINE_LISTENERS.remove(declineSink);
          declineSink = null;
        }
      }
    });
  }

  @Override
  public void onDetachedFromEngine(FlutterPluginBinding binding) {
    if (proximity != null) { proximity.dispose(); proximity = null; }
    channel.setMethodCallHandler(null);
    calls.setMethodCallHandler(null);
    synchronized (DECLINE_LISTENERS) {
      if (declineSink != null) DECLINE_LISTENERS.remove(declineSink);
      declineSink = null;
    }
    declineEvents.setStreamHandler(null);
    declineEvents = null;
    calls = null;
    channel = null;
    synchronized (this) {
      releaseAttachedForegroundRuntime();
      context = null;
    }
  }

  @Override
  public void onMethodCall(MethodCall call, MethodChannel.Result result) {
    try {
      handleMethodCall(call, result);
    } catch (RuntimeException failure) {
      result.error("native_storage_unavailable", "Native protected state unavailable", null);
    }
  }

  private void handleMethodCall(MethodCall call, MethodChannel.Result result) {
    if ("acquireForegroundMessagingRuntimeLease".equals(call.method)) {
      Context appContext = context;
      boolean acquired = acquireAttachedForegroundRuntime();
      if (acquired && appContext != null && hasDeclineListener()) {
        NativeActionWork.submit(
            () -> PeerlinkCallDeclineJob.handoffPendingToForeground(appContext),
            NativeActionWork::warn);
      }
      result.success(acquired);
      return;
    }
    if ("releaseForegroundMessagingRuntimeLease".equals(call.method)) {
      releaseAttachedForegroundRuntime();
      result.success(null);
      return;
    }
    if ("ackNotificationDecline".equals(call.method)) {
      try {
        PeerlinkCallDeclineJob.ack(context, asString(call.arguments));
        result.success(null);
      } catch (RuntimeException error) {
        result.error("call_action_ack_failed", error.getClass().getSimpleName(), null);
      }
      return;
    }
    if ("releaseNotificationDecline".equals(call.method)) {
      try {
        String callId = asString(call.arguments);
        PeerlinkCallDeclineJob.releaseForeground(context, callId);
        PeerlinkCallDeclineJob.schedule(context, false);
        result.success(null);
      } catch (RuntimeException error) {
        result.error("call_action_release_failed", error.getClass().getSimpleName(), null);
      }
      return;
    }
    if ("showIncomingCall".equals(call.method) && call.arguments instanceof java.util.Map) {
      result.success(PeerlinkCallNotificationRenderer.show(context, (java.util.Map<?, ?>) call.arguments));
      return;
    }
    if ("cancelIncomingCall".equals(call.method) || "connectIncomingCall".equals(call.method)) {
      PeerlinkCallNotificationRenderer.cancel(context, asString(call.arguments),
          "cancelIncomingCall".equals(call.method));
      result.success(null);
      return;
    }
    if ("cancelAllCallNotifications".equals(call.method)) {
      PeerlinkCallNotificationRenderer.cancelAll(context);
      result.success(null);
      return;
    }
    if ("showMessageNotification".equals(call.method)) {
      if (!(call.arguments instanceof java.util.Map)) {
        result.error("invalid_message_notification", "Message values are required", null);
        return;
      }
      java.util.Map<?, ?> values = (java.util.Map<?, ?>) call.arguments;
      String chatId = asString(values.get("chatId"));
      String title = asString(values.get("title"));
      String body = asString(values.get("body"));
      String messageId = asString(values.get("messageId"));
      if (chatId.isEmpty() || title.isEmpty() || body.isEmpty()) {
        result.error("invalid_message_notification", "Chat, title and body are required", null);
        return;
      }
      show(chatId, title, body, messageId);
      result.success(null);
      return;
    }
    if ("cancelAllMessageNotifications".equals(call.method)) {
      String chatId = asString(call.arguments);
      if (chatId.isEmpty()) {
        result.error("invalid_chat_id", "A chat ID is required", null);
        return;
      }
      cancelForChat(chatId);
      result.success(null);
      return;
    }
    result.notImplemented();
  }

  private void show(String chatId, String title, String body, String messageId) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
        && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
      return;
    }
    ensureChannel();
    Intent launchIntent = context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
    if (launchIntent == null) return;
    launchIntent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP | Intent.FLAG_ACTIVITY_SINGLE_TOP);
    launchIntent.putExtra(EXTRA_CHAT_ID, chatId);
    int notificationId = (messageId.isEmpty()
        ? chatId + ":" + body + ":" + System.currentTimeMillis()
        : chatId + ":" + messageId).hashCode();
    PendingIntent pendingIntent = PendingIntent.getActivity(
        context,
        notificationId,
        launchIntent,
        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
        ? new Notification.Builder(context, MESSAGE_CHANNEL_ID)
        : new Notification.Builder(context);
    Notification notification = builder
        .setSmallIcon(context.getApplicationInfo().icon)
        .setContentTitle(title)
        .setContentText(body)
        .setCategory(Notification.CATEGORY_MESSAGE)
        .setVisibility(Notification.VISIBILITY_PRIVATE)
        .setPriority(Notification.PRIORITY_HIGH)
        .setAutoCancel(true)
        .setContentIntent(pendingIntent)
        .build();
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    try {
      remember(context, chatId, notificationId);
    } catch (RuntimeException failure) {
      Log.w("PeerLinkMessages", "Notification bookkeeping unavailable");
    }
    manager.notify(notificationId, notification);
  }

  private void ensureChannel() {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    if (manager.getNotificationChannel(MESSAGE_CHANNEL_ID) != null) return;
    NotificationChannel channel = new NotificationChannel(
        MESSAGE_CHANNEL_ID, "Сообщения", NotificationManager.IMPORTANCE_HIGH);
    channel.setDescription("Новые сообщения PeerLink X");
    channel.setLockscreenVisibility(Notification.VISIBILITY_PRIVATE);
    manager.createNotificationChannel(channel);
  }

  public static synchronized void remember(Context context, String chatId, int notificationId) {
    android.content.SharedPreferences prefs = ProtectedPreferences.open(context, PREFS_NAME);
    String key = "ids:" + chatId;
    java.util.Set<String> ids = new java.util.HashSet<>(prefs.getStringSet(key, java.util.Collections.emptySet()));
    ids.add(Integer.toString(notificationId));
    prefs.edit().putStringSet(key, ids).apply();
  }

  private void cancelForChat(String chatId) {
    cancelForChat(context, chatId);
  }

  public static synchronized void cancelForChat(Context context, String chatId) {
    android.content.SharedPreferences prefs = ProtectedPreferences.open(context, PREFS_NAME);
    String key = "ids:" + chatId;
    NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
    for (String rawId : prefs.getStringSet(key, java.util.Collections.emptySet())) {
      try {
        manager.cancel(Integer.parseInt(rawId));
      } catch (NumberFormatException ignored) {
        // Corrupted preference cannot affect other notifications.
      }
    }
    prefs.edit().remove(key).apply();
  }

  private static String asString(Object value) {
    return value instanceof String ? ((String) value).trim() : "";
  }
}
