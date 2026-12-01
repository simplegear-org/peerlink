// Copyright 2020 The Chromium Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.firebase.messaging;

import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.SystemClock;
import android.util.Log;
import androidx.annotation.NonNull;
import io.flutter.embedding.engine.FlutterShellArgs;
import java.util.Collections;
import java.util.LinkedList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

public class FlutterFirebaseMessagingBackgroundService extends JobIntentService {
  private static final String TAG = "FLTFireMsgService";

  private static final List<PendingWake> messagingQueue =
      Collections.synchronizedList(new LinkedList<>());

  private static final class PendingWake {
    final Intent intent;
    final long at;
    PendingWake(Intent intent, long at) { this.intent = intent; this.at = at; }
  }

  static void queuePending(Intent intent, long now) {
    synchronized (messagingQueue) {
      messagingQueue.removeIf(wake -> now - wake.at >= 30000);
      if (messagingQueue.size() >= 16) messagingQueue.remove(0);
      messagingQueue.add(new PendingWake(intent, now));
    }
  }

  static List<Intent> drainPending(long now) {
    synchronized (messagingQueue) {
      List<Intent> result = new LinkedList<>();
      for (PendingWake wake : messagingQueue) {
        if (now - wake.at < 30000) result.add(wake.intent);
      }
      messagingQueue.clear();
      return result;
    }
  }

  /** Background Dart execution context. */
  private static FlutterFirebaseMessagingBackgroundExecutor flutterBackgroundExecutor;

  /**
   * Schedule the message to be handled by the {@link FlutterFirebaseMessagingBackgroundService}.
   */
  public static void enqueueMessageProcessing(
      Context context, Intent messageIntent, boolean isHighPriority) {
    enqueueWork(
        context,
        FlutterFirebaseMessagingBackgroundService.class,
        FlutterFirebaseMessagingUtils.JOB_ID,
        messageIntent,
        isHighPriority);
  }

  /**
   * Starts the background isolate for the {@link FlutterFirebaseMessagingBackgroundService}.
   *
   * <p>Preconditions:
   *
   * <ul>
   *   <li>The given {@code callbackHandle} must correspond to a registered Dart callback. If the
   *       handle does not resolve to a Dart callback then this method does nothing.
   *   <li>A static {@link #pluginRegistrantCallback} must exist, otherwise a {@link
   *       PluginRegistrantException} will be thrown.
   * </ul>
   */
  @SuppressWarnings("JavadocReference")
  public static void startBackgroundIsolate(long callbackHandle, FlutterShellArgs shellArgs) {
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(
        ContextHolder.getApplicationContext())) return;
    if (flutterBackgroundExecutor != null) {
      Log.w(TAG, "Attempted to start a duplicate background isolate. Returning...");
      return;
    }
    flutterBackgroundExecutor = new FlutterFirebaseMessagingBackgroundExecutor();
    flutterBackgroundExecutor.startBackgroundIsolate(callbackHandle, shellArgs);
  }

  /**
   * Called once the Dart isolate ({@code flutterBackgroundExecutor}) has finished initializing.
   *
   * <p>Invoked by {@link FlutterFirebaseMessagingPlugin} when it receives the {@code
   * FirebaseMessaging.initialized} message. Processes all messaging events that came in while the
   * isolate was starting.
   */
  /* package */
  static void onInitialized() {
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(
        ContextHolder.getApplicationContext())) {
      messagingQueue.clear();
      return;
    }
    Log.i(TAG, "FlutterFirebaseMessagingBackgroundService started!");
    synchronized (messagingQueue) {
      // Handle all the message events received before the Dart isolate was
      // initialized, then clear the queue.
      for (Intent intent : drainPending(SystemClock.elapsedRealtime())) {
        try {
          flutterBackgroundExecutor.executeDartCallbackInBackgroundIsolate(intent, null);
        } catch (RuntimeException failure) {
          Log.w(TAG, "Background notification wake unavailable");
        }
      }
      messagingQueue.clear();
    }
  }

  /**
   * Sets the Dart callback handle for the Dart method that is responsible for initializing the
   * background Dart isolate, preparing it to receive Dart callback tasks requests.
   */
  public static void setCallbackDispatcher(long callbackHandle) {
    FlutterFirebaseMessagingBackgroundExecutor.setCallbackDispatcher(callbackHandle);
  }

  /**
   * Sets the Dart callback handle for the users Dart handler that is responsible for handling
   * messaging events in the background.
   */
  public static void setUserCallbackHandle(long callbackHandle) {
    FlutterFirebaseMessagingBackgroundExecutor.setUserCallbackHandle(callbackHandle);
  }

  @Override
  public void onCreate() {
    super.onCreate();
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(this)) return;
    if (flutterBackgroundExecutor == null) {
      flutterBackgroundExecutor = new FlutterFirebaseMessagingBackgroundExecutor();
    }
    flutterBackgroundExecutor.startBackgroundIsolate();
  }

  /**
   * Executes a Dart callback, as specified within the incoming {@code intent}.
   *
   * <p>Invoked by our {@link JobIntentService} superclass after a call to {@link
   * JobIntentService#enqueueWork(Context, Class, int, Intent, boolean);}.
   *
   * <p>If there are no pre-existing callback execution requests, other than the incoming {@code
   * intent}, then the desired Dart callback is invoked immediately.
   *
   * <p>If there are any pre-existing callback requests that have yet to be executed, the incoming
   * {@code intent} is added to the {@link #messagingQueue} to be invoked later, after all
   * pre-existing callbacks have been executed.
   */
  @Override
  protected void onHandleWork(@NonNull final Intent intent) {
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(this)) return;
    if (flutterBackgroundExecutor == null) return;
    if (!flutterBackgroundExecutor.isDartBackgroundHandlerRegistered()) {
      Log.w(
          TAG,
          "A background message could not be handled in Dart as no onBackgroundMessage handler has"
              + " been registered.");
      return;
    }

    // If we're in the middle of processing queued messages, add the incoming
    // intent to the queue and return.
    synchronized (messagingQueue) {
      if (flutterBackgroundExecutor.isNotRunning()) {
        Log.i(TAG, "Service has not yet started, messages will be queued.");
        queuePending(intent, SystemClock.elapsedRealtime());
        return;
      }
    }

    // There were no pre-existing callback requests. Execute the callback
    // specified by the incoming intent.
    final CountDownLatch latch = new CountDownLatch(1);
    if (!new Handler(getMainLooper()).post(() -> {
      try {
        flutterBackgroundExecutor.executeDartCallbackInBackgroundIsolate(intent, latch);
      } catch (RuntimeException failure) {
        Log.w(TAG, "Background notification wake unavailable");
        latch.countDown();
      }
    })) return;

    try {
      if (!latch.await(25, TimeUnit.SECONDS)) {
        Log.w(TAG, "Background notification wait expired");
      }
    } catch (InterruptedException ex) {
      Thread.currentThread().interrupt();
      Log.w(TAG, "Background notification wait interrupted");
    }
  }
}
