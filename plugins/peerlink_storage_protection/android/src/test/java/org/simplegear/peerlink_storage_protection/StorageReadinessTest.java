// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_storage_protection;

import static org.junit.Assert.*;
import android.content.Context;
import java.io.File;
import java.nio.file.Files;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class StorageReadinessTest {
  @Test public void admissionRequiresExactCompletedCertificate() throws Exception {
    Context context = RuntimeEnvironment.getApplication();
    File marker = new File(context.getFilesDir(), "peerlink/migration/exclusive-ready-v2");
    marker.delete();
    assertFalse(StorageReadiness.isReady(context));
    assertFalse(marker.exists());
    marker.getParentFile().mkdirs();
    for (String value : new String[] {"", "staging", "complete\n", "invalid!"}) {
      Files.write(marker.toPath(), value.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
      assertFalse(StorageReadiness.isReady(context));
    }
    Files.write(marker.toPath(), "complete".getBytes(java.nio.charset.StandardCharsets.US_ASCII));
    assertTrue(StorageReadiness.isReady(context));
    marker.delete();
    assertFalse(StorageReadiness.isReady(context));
  }
}
