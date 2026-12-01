// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import static org.junit.Assert.*;
import android.content.Context;
import android.content.Intent;
import java.io.File;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
import org.robolectric.util.ReflectionHelpers;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class MigrationStartupGateTest {
  @Test public void receiverAndPersistedJobCannotStartRuntimeOrCacheWhileGated() {
    Context context = RuntimeEnvironment.getApplication();
    ContextHolder.setApplicationContext(context);
    new File(context.getFilesDir(), "peerlink/migration/exclusive-ready-v2").delete();
    FlutterFirebaseMessagingReceiver.notifications.clear();
    Intent message = new Intent().putExtra("google.message_id", "synthetic")
        .putExtra("gcm.n.e", "1").putExtra("gcm.n.body", "synthetic");
    new FlutterFirebaseMessagingReceiver().onReceive(context, message);
    assertTrue(FlutterFirebaseMessagingReceiver.notifications.isEmpty());
    ReflectionHelpers.setStaticField(FlutterFirebaseMessagingBackgroundService.class,
        "flutterBackgroundExecutor", null);
    FlutterFirebaseMessagingBackgroundService service = Robolectric
        .buildService(FlutterFirebaseMessagingBackgroundService.class).create().get();
    service.onHandleWork(message);
    assertNull(ReflectionHelpers.getStaticField(FlutterFirebaseMessagingBackgroundService.class,
        "flutterBackgroundExecutor"));
    service.onDestroy();
  }
}
