// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import android.content.Context;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.os.PowerManager;
import android.util.Log;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodChannel;
import java.util.HashMap;
import java.util.Map;

/** Engine-scoped sensor/screen lease only. Calls in Dart owns media policy. */
final class PeerlinkCallProximity implements SensorEventListener, EventChannel.StreamHandler {
  private final SensorManager sensors;
  private final Sensor sensor;
  private final PowerManager power;
  private final MethodChannel methods;
  private final EventChannel events;
  private EventChannel.EventSink sink;
  private PowerManager.WakeLock screenLease;
  private String sessionId;
  private boolean near;

  PeerlinkCallProximity(Context context, BinaryMessenger messenger) {
    sensors = (SensorManager) context.getSystemService(Context.SENSOR_SERVICE);
    sensor = sensors == null ? null : sensors.getDefaultSensor(Sensor.TYPE_PROXIMITY);
    power = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
    methods = new MethodChannel(messenger, "peerlink/call_proximity/methods");
    events = new EventChannel(messenger, "peerlink/call_proximity/events");
    events.setStreamHandler(this);
    methods.setMethodCallHandler((call, result) -> {
      if (!"setCallProximityMonitoring".equals(call.method)) { result.notImplemented(); return; }
      stop();
      if (Boolean.TRUE.equals(call.argument("enabled"))) {
        Object rawSession = call.argument("sessionId");
        if (!(rawSession instanceof String) || ((String) rawSession).isEmpty()) {
          result.error("invalid_args", "Call session required", null); return;
        }
        try { start((String) rawSession); }
        catch (RuntimeException failure) {
          stop();
          result.error("proximity_unavailable", "Proximity unavailable", null); return;
        }
      }
      result.success(null);
    });
  }

  void start(String session) {
    if (sensor == null) return;
    sessionId = session;
    if (!sensors.registerListener(this, sensor, SensorManager.SENSOR_DELAY_NORMAL)) {
      stop(); return;
    }
    // Android supplies screen-off behavior; no Activity, service or audio owner.
    if (power != null && power.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) {
      screenLease = power.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK,
          "PeerLink:CallProximity");
      screenLease.setReferenceCounted(false);
      screenLease.acquire();
    }
  }

  void stop() {
    sessionId = null;
    near = false;
    try { if (sensors != null) sensors.unregisterListener(this); }
    catch (RuntimeException failure) { Log.w("PeerLinkProximity", "Sensor cleanup failed"); }
    if (screenLease != null) {
      try { if (screenLease.isHeld()) screenLease.release(); }
      catch (RuntimeException failure) { Log.w("PeerLinkProximity", "Screen lease release failed"); }
      screenLease = null;
    }
  }

  private void emit() {
    if (sink == null || sessionId == null) return;
    Map<String, Object> value = new HashMap<>();
    value.put("sessionId", sessionId);
    value.put("near", near);
    try { sink.success(value); }
    catch (RuntimeException failure) {
      Log.w("PeerLinkProximity", "Sensor handoff failed");
      stop();
    }
  }

  @Override public void onSensorChanged(SensorEvent event) {
    if (sessionId == null || event.values.length == 0) return;
    near = event.values[0] < Math.min(sensor.getMaximumRange(), 5f);
    emit();
  }
  @Override public void onAccuracyChanged(Sensor sensor, int accuracy) {}
  @Override public void onListen(Object arguments, EventChannel.EventSink sink) {
    this.sink = sink; emit();
  }
  @Override public void onCancel(Object arguments) { sink = null; stop(); }
  void dispose() {
    stop(); sink = null;
    methods.setMethodCallHandler(null);
    events.setStreamHandler(null);
  }
}
