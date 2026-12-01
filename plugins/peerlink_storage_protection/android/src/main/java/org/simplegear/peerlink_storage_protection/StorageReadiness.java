// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_storage_protection;

import android.content.Context;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

/** Read-only admission; no keys, preferences, database or runtime creation. */
public final class StorageReadiness {
  private StorageReadiness() {}
  public static boolean isReady(Context context) {
    if (context == null) return false;
    try {
      File marker = new File(context.getFilesDir().getCanonicalFile(), "peerlink/migration/exclusive-ready-v2");
      if (!marker.isFile() || marker.length() != 8 ||
          !marker.getCanonicalPath().equals(marker.getAbsolutePath())) return false;
      try (FileInputStream input = new FileInputStream(marker)) {
        byte[] bytes = new byte[9];
        int size = input.read(bytes);
        return size == 8 && "complete".equals(new String(bytes, 0, size, StandardCharsets.US_ASCII));
      }
    } catch (IOException | RuntimeException failure) {
      return false;
    }
  }
}
