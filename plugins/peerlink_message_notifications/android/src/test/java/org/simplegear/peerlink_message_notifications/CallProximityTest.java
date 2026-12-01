// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import static org.junit.Assert.*;
import android.content.Context;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorManager;
import android.os.PowerManager;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import java.lang.reflect.Proxy;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;
import org.robolectric.shadows.ShadowSensor;
import org.robolectric.shadows.ShadowSensorManager;
import org.robolectric.shadows.ShadowPowerManager;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class CallProximityTest {
  private SensorManager manager;
  private PeerlinkCallProximity port;
  private final List<Object> emitted = new ArrayList<>();
  @Before public void setup() {
    Context context = RuntimeEnvironment.getApplication();
    manager = (SensorManager) context.getSystemService(Context.SENSOR_SERVICE);
    Sensor proximity = ShadowSensor.newInstance(Sensor.TYPE_PROXIMITY);
    Shadows.shadowOf(proximity).setMaximumRange(5f);
    Shadows.shadowOf(manager).addSensor(proximity);
    Shadows.shadowOf((PowerManager) context.getSystemService(Context.POWER_SERVICE))
        .setIsWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, true);
    BinaryMessenger messenger = (BinaryMessenger) Proxy.newProxyInstance(
        BinaryMessenger.class.getClassLoader(), new Class<?>[] {BinaryMessenger.class},
        (proxy, method, args) -> null);
    port = new PeerlinkCallProximity(context, messenger);
    port.onListen(null, new EventChannel.EventSink() {
      public void success(Object value) { emitted.add(value); }
      public void error(String code, String message, Object details) { fail(code); }
      public void endOfStream() {}
    });
  }
  @Test public void nearFarCarriesSessionAndRetiresSensorAndScreenLease() {
    port.start("call");
    assertTrue(Shadows.shadowOf(manager).hasListener(port));
    PowerManager.WakeLock lease = ShadowPowerManager.getLatestWakeLock();
    assertNotNull(lease);
    assertTrue(lease.isHeld());
    SensorEvent event = ShadowSensorManager.createSensorEvent(1);
    event.values[0] = 0;
    port.onSensorChanged(event);
    event.values[0] = 5;
    port.onSensorChanged(event);
    assertEquals(Map.of("sessionId", "call", "near", true), emitted.get(0));
    assertEquals(Map.of("sessionId", "call", "near", false), emitted.get(1));
    port.stop();
    assertFalse(lease.isHeld());
    assertFalse(Shadows.shadowOf(manager).hasListener(port));
    port.onSensorChanged(event);
    assertEquals(2, emitted.size());
    port.dispose();
  }
  @Test public void engineOrListenerTeardownCannotLeaveScreenLeaseHeld() {
    port.start("call");
    PowerManager.WakeLock lease = ShadowPowerManager.getLatestWakeLock();
    port.onCancel(null);
    assertFalse(lease.isHeld());
    assertFalse(Shadows.shadowOf(manager).hasListener(port));
    port.start("next");
    lease = ShadowPowerManager.getLatestWakeLock();
    port.dispose();
    assertFalse(lease.isHeld());
    assertFalse(Shadows.shadowOf(manager).hasListener(port));
  }
}
