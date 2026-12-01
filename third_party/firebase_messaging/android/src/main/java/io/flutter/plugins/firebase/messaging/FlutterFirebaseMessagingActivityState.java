// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.os.Bundle;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.android.FlutterFragmentActivity;
import java.util.Collections;
import java.util.Set;
import java.util.WeakHashMap;

/** Process-local Android lifecycle seam. A receiver's process priority is not UI visibility. */
final class FlutterFirebaseMessagingActivityState implements Application.ActivityLifecycleCallbacks {
  private static final FlutterFirebaseMessagingActivityState INSTANCE =
      new FlutterFirebaseMessagingActivityState();
  private final Set<Activity> resumed = Collections.newSetFromMap(new WeakHashMap<>());
  private Application registeredApplication;

  static synchronized void initialize(Context context) {
    Context app = context instanceof Application ? context :
        (context == null ? null : context.getApplicationContext());
    if (app instanceof Application && INSTANCE.registeredApplication != app) {
      if (INSTANCE.registeredApplication != null) {
        INSTANCE.registeredApplication.unregisterActivityLifecycleCallbacks(INSTANCE);
      }
      synchronized (INSTANCE.resumed) { INSTANCE.resumed.clear(); }
      INSTANCE.registeredApplication = (Application) app;
      INSTANCE.registeredApplication.registerActivityLifecycleCallbacks(INSTANCE);
    }
  }

  static boolean isResumed() {
    synchronized (INSTANCE.resumed) { return !INSTANCE.resumed.isEmpty(); }
  }

  @Override public void onActivityResumed(Activity activity) {
    if (activity instanceof FlutterActivity || activity instanceof FlutterFragmentActivity) {
      synchronized (resumed) { resumed.add(activity); }
    }
  }
  @Override public void onActivityPaused(Activity activity) {
    synchronized (resumed) { resumed.remove(activity); }
  }
  @Override public void onActivityDestroyed(Activity activity) {
    synchronized (resumed) { resumed.remove(activity); }
  }
  @Override public void onActivityCreated(Activity activity, Bundle state) {}
  @Override public void onActivityStarted(Activity activity) {}
  @Override public void onActivityStopped(Activity activity) {}
  @Override public void onActivitySaveInstanceState(Activity activity, Bundle state) {}
}
