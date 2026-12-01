// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_message_notifications;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/** Bounded process-local OS action worker; the existing encrypted queue is durable. */
final class NativeActionWork {
  private static final ThreadPoolExecutor worker = new ThreadPoolExecutor(
      0, 1, 30, TimeUnit.SECONDS, new ArrayBlockingQueue<>(16),
      new ThreadPoolExecutor.AbortPolicy());

  static void submit(Runnable action, Runnable rejected) {
    try {
      worker.execute(() -> {
        try { action.run(); }
        catch (RuntimeException failure) {
          warn();
          rejected.run();
        }
      });
    } catch (RuntimeException failure) {
      warn();
      rejected.run();
    }
  }

  static void receive(Runnable action, Runnable finish) {
    Handler main = new Handler(Looper.getMainLooper());
    AtomicBoolean finished = new AtomicBoolean();
    Runnable complete = new Runnable() {
      @Override public void run() {
        if (!finished.compareAndSet(false, true)) return;
        main.removeCallbacks(this);
        finish.run();
      }
    };
    if (!main.postDelayed(complete, 8000)) { complete.run(); return; }
    submit(() -> {
      try { if (!finished.get()) action.run(); }
      finally { complete.run(); }
    }, complete);
  }

  static void warn() {
    Log.w("PeerLinkCallAction", "Native action work deferred");
  }
}
