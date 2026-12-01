// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.Executor;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/** Process-local OS callback seam; no domain state or delivery acknowledgement. */
final class NotificationCallbackWork {
  // Separate workers keep a stalled Keystore/commit from blocking live delivery.
  // Idle threads retire; rejected/expired work is never run on the caller thread.
  static final Executor delivery = boundedExecutor();
  static final Executor persistence = boundedExecutor();
  static final long DEADLINE_MS = 8000;

  static ThreadPoolExecutor boundedExecutor() {
    return new ThreadPoolExecutor(0, 1, 30, TimeUnit.SECONDS,
        new ArrayBlockingQueue<>(16), new ThreadPoolExecutor.AbortPolicy());
  }

  interface Deadline {
    void start(Runnable action);
    void cancel(Runnable action);
  }

  static Deadline deadline() {
    Handler handler = new Handler(Looper.getMainLooper());
    return new Deadline() {
      public void start(Runnable action) {
        if (!handler.postDelayed(action, DEADLINE_MS)) throw new IllegalStateException();
      }
      public void cancel(Runnable action) { handler.removeCallbacks(action); }
    };
  }

  static void run(Executor deliveryWorker, Executor cacheWorker, Deadline deadline,
      Runnable deliver, Runnable persist, Runnable finish) {
    AtomicBoolean finished = new AtomicBoolean();
    Runnable complete = new Runnable() {
      @Override public void run() {
        if (!finished.compareAndSet(false, true)) return;
        deadline.cancel(this);
        finish.run();
      }
    };
    try {
      deadline.start(complete);
      deliveryWorker.execute(() -> {
        if (finished.get()) return;
        try {
          deliver.run();
        } catch (RuntimeException failure) {
          warn();
        } finally {
          try {
            cacheWorker.execute(() -> {
              try {
                if (!finished.get()) persist.run();
              } catch (RuntimeException failure) {
                warn();
              } finally {
                complete.run();
              }
            });
          } catch (RuntimeException failure) {
            warn();
            complete.run();
          }
        }
      });
    } catch (RuntimeException failure) {
      warn();
      complete.run();
    }
  }

  static void warn() {
    Log.w("FLTFireMsgReceiver", "Notification callback work unavailable");
  }
}
