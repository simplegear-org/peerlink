// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import static org.junit.Assert.*;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Executor;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class NotificationCallbackWorkTest {
  private static class Timer implements NotificationCallbackWork.Deadline {
    Runnable timeout;
    int cancelled;
    public void start(Runnable action) { timeout = action; }
    public void cancel(Runnable action) { cancelled++; }
  }
  private final Timer timer = new Timer();
  private final AtomicInteger finishes = new AtomicInteger();
  private final List<Runnable> cache = new ArrayList<>();
  private final Executor rejected = action -> { throw new RejectedExecutionException(); };

  @Test public void deliversBeforeCacheAndFinishesOnce() {
    AtomicInteger live = new AtomicInteger(), persisted = new AtomicInteger();
    NotificationCallbackWork.run(Runnable::run, cache::add, timer,
        live::incrementAndGet, persisted::incrementAndGet, finishes::incrementAndGet);
    assertEquals(1, live.get());
    assertEquals(0, finishes.get());
    cache.get(0).run();
    timer.timeout.run();
    assertEquals(1, finishes.get());
    assertEquals(1, persisted.get());
    assertEquals(1, timer.cancelled);
  }
  @Test public void deliveryRejectionFinishes() {
    NotificationCallbackWork.run(rejected, Runnable::run, timer,
        () -> fail(), () -> fail(), finishes::incrementAndGet);
    assertEquals(1, finishes.get());
  }
  @Test public void persistenceRejectionDoesNotSuppressLiveDelivery() {
    AtomicInteger live = new AtomicInteger();
    NotificationCallbackWork.run(Runnable::run, rejected, timer,
        live::incrementAndGet, () -> fail(), finishes::incrementAndGet);
    assertEquals(1, live.get());
    assertEquals(1, finishes.get());
  }
  @Test public void throwingStoreStillFinishes() {
    NotificationCallbackWork.run(Runnable::run, Runnable::run, timer,
        () -> {}, () -> { throw new IllegalStateException(); }, finishes::incrementAndGet);
    assertEquals(1, finishes.get());
  }
  @Test public void throwingDeliveryStillAttemptsCacheAndFinishes() {
    AtomicInteger stored = new AtomicInteger();
    NotificationCallbackWork.run(Runnable::run, Runnable::run, timer,
        () -> { throw new SecurityException(); }, stored::incrementAndGet, finishes::incrementAndGet);
    assertEquals(1, stored.get());
    assertEquals(1, finishes.get());
  }
  @Test public void deadlineSkipsQueuedPersistence() {
    NotificationCallbackWork.run(Runnable::run, cache::add, timer,
        () -> {}, () -> fail(), finishes::incrementAndGet);
    timer.timeout.run();
    cache.get(0).run();
    assertEquals(1, finishes.get());
  }
  @Test public void expiredDeliveryNeverStartsLate() {
    List<Runnable> deliveries = new ArrayList<>();
    NotificationCallbackWork.run(deliveries::add, cache::add, timer,
        () -> fail(), () -> fail(), finishes::incrementAndGet);
    timer.timeout.run();
    deliveries.get(0).run();
    assertTrue(cache.isEmpty());
    assertEquals(1, finishes.get());
  }
  @Test public void unavailableDeadlineFinishesWithoutWork() {
    Timer broken = new Timer() {
      @Override public void start(Runnable action) { throw new IllegalStateException(); }
    };
    NotificationCallbackWork.run(Runnable::run, Runnable::run, broken,
        () -> fail(), () -> fail(), finishes::incrementAndGet);
    assertEquals(1, finishes.get());
  }
  @Test public void workersAreBoundedAndRetire() {
    ThreadPoolExecutor worker = NotificationCallbackWork.boundedExecutor();
    try {
      assertEquals(0, worker.getCorePoolSize());
      assertEquals(1, worker.getMaximumPoolSize());
      assertEquals(16, worker.getQueue().remainingCapacity());
      assertTrue(worker.getKeepAliveTime(java.util.concurrent.TimeUnit.SECONDS) > 0);
    } finally { worker.shutdownNow(); }
  }
  @Test public void memoryTapCacheIsBounded() {
    FlutterFirebaseMessagingReceiver.notifications.clear();
    for (int i = 0; i < 150; i++) {
      FlutterFirebaseMessagingReceiver.notifications.put("m" + i, null);
    }
    assertEquals(100, FlutterFirebaseMessagingReceiver.notifications.size());
    assertFalse(FlutterFirebaseMessagingReceiver.notifications.containsKey("m0"));
    FlutterFirebaseMessagingReceiver.notifications.clear();
  }
  @Test public void preInitializationBurstIsBoundedAndExpires() {
    FlutterFirebaseMessagingBackgroundService.drainPending(Long.MAX_VALUE);
    for (int i = 0; i < 50; i++) {
      FlutterFirebaseMessagingBackgroundService.queuePending(new android.content.Intent("m" + i), 100);
    }
    List<android.content.Intent> retained = FlutterFirebaseMessagingBackgroundService.drainPending(101);
    assertEquals(16, retained.size());
    assertEquals("m34", retained.get(0).getAction());
    FlutterFirebaseMessagingBackgroundService.queuePending(new android.content.Intent("expired"), 100);
    assertTrue(FlutterFirebaseMessagingBackgroundService.drainPending(30100).isEmpty());
  }
  @Test public void missingEngineReleasesBackgroundWaiter() {
    java.util.concurrent.CountDownLatch latch = new java.util.concurrent.CountDownLatch(1);
    new FlutterFirebaseMessagingBackgroundExecutor()
        .executeDartCallbackInBackgroundIsolate(new android.content.Intent(), latch);
    assertEquals(0, latch.getCount());
  }
}
