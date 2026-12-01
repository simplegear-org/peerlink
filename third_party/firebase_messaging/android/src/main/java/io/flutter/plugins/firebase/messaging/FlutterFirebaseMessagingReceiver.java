// Copyright 2020 The Chromium Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.firebase.messaging;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Parcel;
import android.util.Log;
import com.google.firebase.messaging.RemoteMessage;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;

public class FlutterFirebaseMessagingReceiver extends BroadcastReceiver {
  private static final String TAG = "FLTFireMsgReceiver";
  static final Map<String, RemoteMessage> notifications = Collections.synchronizedMap(
      new LinkedHashMap<String, RemoteMessage>() {
        @Override protected boolean removeEldestEntry(Map.Entry<String, RemoteMessage> eldest) {
          return size() > 100;
        }
      });

  @Override
  public void onReceive(Context context, Intent intent) {
    try {
      receive(context, intent);
    } catch (RuntimeException failure) {
      NotificationCallbackWork.warn();
    }
  }

  private void receive(Context context, Intent intent) {
    if (!org.simplegear.peerlink_storage_protection.StorageReadiness.isReady(context)) return;
    Log.d(TAG, "broadcast received for message");
    if (ContextHolder.getApplicationContext() == null) {
      Context aContext = context;
      if (context.getApplicationContext() != null) {
        aContext = context.getApplicationContext();
      }

      ContextHolder.setApplicationContext(aContext);
    }

    if (intent == null || intent.getExtras() == null) {
      Log.d(
          TAG,
          "broadcast received but intent contained no extras to process RemoteMessage. Operation"
              + " cancelled.");
      return;
    }

    RemoteMessage remoteMessage = new RemoteMessage(intent.getExtras());

    // Keep the in-memory message available to the plugin on the main thread; it is
    // read from the main thread when a notification is tapped.
    if (remoteMessage.getNotification() != null) {
      notifications.put(remoteMessage.getMessageId(), remoteMessage);
    }

    // goAsync() keeps the broadcast alive until pendingResult.finish() so the
    // remaining work can safely run off the main thread.
    final PendingResult pendingResult = goAsync();
    NotificationCallbackWork.run(
        NotificationCallbackWork.delivery, NotificationCallbackWork.persistence,
        NotificationCallbackWork.deadline(),
        () -> {
          if (FlutterFirebaseMessagingUtils.isApplicationForeground(context)) {
            FlutterFirebaseRemoteMessageLiveData.getInstance().postRemoteMessage(remoteMessage);
            return;
          }
          Intent onBackgroundMessageIntent =
              new Intent(context, FlutterFirebaseMessagingBackgroundService.class);
          Parcel parcel = Parcel.obtain();
          try {
            remoteMessage.writeToParcel(parcel, 0);
            // Preserve the entire upstream RemoteMessage parcel for the existing service.
            onBackgroundMessageIntent.putExtra(
                FlutterFirebaseMessagingUtils.EXTRA_REMOTE_MESSAGE, parcel.marshall());

            FlutterFirebaseMessagingBackgroundService.enqueueMessageProcessing(
                context,
                onBackgroundMessageIntent,
                remoteMessage.getOriginalPriority() == RemoteMessage.PRIORITY_HIGH);
          } finally {
            parcel.recycle();
          }
        },
        () -> {
          if (remoteMessage.getNotification() != null) {
            FlutterFirebaseMessagingStore.getInstance().storeFirebaseMessage(remoteMessage);
          }
        },
        () -> { if (pendingResult != null) pendingResult.finish(); });
  }
}
