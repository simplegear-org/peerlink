// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_storage_protection;

import static org.junit.Assert.*;
import android.content.Context;
import android.content.SharedPreferences;
import java.lang.reflect.Proxy;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class ProtectedPreferencesTest {
  private SharedPreferences raw;
  private SecretKey key;
  private ProtectedPreferences prefs;
  @Before public void setup() throws Exception {
    raw = RuntimeEnvironment.getApplication().getSharedPreferences("fixture", Context.MODE_PRIVATE);
    raw.edit().clear().commit();
    KeyGenerator generator = KeyGenerator.getInstance("AES");
    generator.init(256);
    key = generator.generateKey();
    prefs = reopen();
  }
  private ProtectedPreferences reopen() { return new ProtectedPreferences(raw, "projection", create -> key); }

  @Test public void migrationPreservesTypesAndHidesKeysAndValues() {
    raw.edit().putString("PRIVATE_ID", "PRIVATE_NAME").putStringSet("blocked_peers",
        new HashSet<>(Arrays.asList("PRIVATE_A", "PRIVATE_B")))
        .putLong("lease", 1234567890123L).putInt("attempts", 2).putFloat("f", 1.5f).putBoolean("b", true).commit();
    Map<String, ?> before = raw.getAll();
    assertEquals(before, prefs.getAll());
    assertEquals(1, raw.getAll().size());
    assertFalse(raw.getAll().toString().contains("PRIVATE_"));
    assertFalse(raw.getAll().toString().contains("blocked_peers"));
    prefs = reopen();
    assertEquals(before, prefs.getAll());
    assertEquals(1234567890123L, prefs.getLong("lease", 0));
    assertEquals(2, prefs.getInt("attempts", 0));
    assertEquals(1.5f, prefs.getFloat("f", 0), 0);
    assertTrue(prefs.getBoolean("b", false));
  }

  @Test public void editorMergesAgainstLatestStateAcrossAdapters() {
    SharedPreferences.Editor one = prefs.edit().putString("a", "one");
    assertTrue(reopen().edit().putString("b", "two").commit());
    assertTrue(one.commit());
    assertEquals("one", reopen().getString("a", null));
    assertEquals("two", reopen().getString("b", null));
  }

  @Test public void unavailableKeyPreservesLegacyAndCanRetry() {
    raw.edit().putString("private", "CANARY").commit();
    Map<String, ?> before = raw.getAll();
    ProtectedPreferences broken = new ProtectedPreferences(raw, "projection", create -> { throw new GeneralSecurityException(); });
    assertThrows(IllegalStateException.class, broken::getAll);
    assertFalse(broken.edit().clear().commit());
    assertEquals(before, raw.getAll());
    assertEquals("CANARY", prefs.getString("private", null));
  }

  @Test public void missingKeyNeverResetsExistingCiphertext() {
    prefs.edit().putString("id", "CANARY").apply();
    Map<String, ?> before = raw.getAll();
    AtomicInteger creations = new AtomicInteger();
    ProtectedPreferences broken = new ProtectedPreferences(raw, "projection", create -> {
      if (create) creations.incrementAndGet();
      throw new GeneralSecurityException();
    });
    assertThrows(IllegalStateException.class, broken::getAll);
    assertFalse(broken.edit().clear().putString("id", "new").commit());
    assertEquals(0, creations.get());
    assertEquals(before, raw.getAll());
  }

  @Test public void ciphertextCannotMoveBetweenProjectionNames() {
    prefs.edit().putString("id", "CANARY").apply();
    Map<String, ?> before = raw.getAll();
    ProtectedPreferences other = new ProtectedPreferences(raw, "other", create -> key);
    assertThrows(IllegalStateException.class, other::getAll);
    assertFalse(other.edit().clear().commit());
    assertEquals(before, raw.getAll());
  }

  @Test public void corruptCiphertextCannotBeClearedOrOverwritten() {
    prefs.edit().putString("id", "CANARY").apply();
    raw.edit().putString("sealed_v1", "v2:invalid").commit();
    Map<String, ?> before = raw.getAll();
    assertThrows(IllegalStateException.class, prefs::getAll);
    assertThrows(IllegalStateException.class, () -> prefs.edit().putString("id", "next").apply());
    assertFalse(prefs.edit().clear().commit());
    assertEquals(before, raw.getAll());
  }

  @Test public void updatesRemovalsAndEmptyStoreStayEncrypted() {
    prefs.edit().putString("id", "CANARY").putInt("attempts", 1).apply();
    prefs.edit().remove("id").putInt("attempts", 2).apply();
    assertNull(reopen().getString("id", null));
    assertEquals(2, reopen().getInt("attempts", 0));
    prefs.edit().clear().apply();
    assertTrue(reopen().getAll().isEmpty());
    assertEquals(1, raw.getAll().size());
  }

  @Test public void boundsRejectLargePayloadWithoutDestroyingCurrentState() {
    prefs.edit().putString("id", "CANARY").apply();
    Map<String, ?> before = raw.getAll();
    assertFalse(prefs.edit().putString("large", "x".repeat(1024 * 1024 + 1)).commit());
    assertEquals(before, raw.getAll());
  }

  @Test public void failedMigrationCommitBlocksReadsUntilRetry() {
    raw.edit().putString("id", "CANARY").commit();
    AtomicBoolean fail = new AtomicBoolean(true);
    SharedPreferences faulty = (SharedPreferences) Proxy.newProxyInstance(getClass().getClassLoader(),
        new Class<?>[] {SharedPreferences.class}, (proxy, method, args) -> {
          Object value = method.invoke(raw, args);
          if (!method.getName().equals("edit")) return value;
          SharedPreferences.Editor real = (SharedPreferences.Editor) value;
          return Proxy.newProxyInstance(getClass().getClassLoader(), new Class<?>[] {SharedPreferences.Editor.class},
              (editorProxy, operation, arguments) -> {
                if (operation.getName().equals("commit") && fail.get()) { real.commit(); return false; }
                Object result = operation.invoke(real, arguments);
                return result == real ? editorProxy : result;
              });
        });
    ProtectedPreferences retrying = new ProtectedPreferences(faulty, "projection", create -> key);
    assertThrows(IllegalStateException.class, retrying::getAll);
    assertThrows(IllegalStateException.class, retrying::getAll);
    fail.set(false);
    assertEquals("CANARY", retrying.getString("id", null));
    assertEquals("CANARY", reopen().getString("id", null));
  }
}
