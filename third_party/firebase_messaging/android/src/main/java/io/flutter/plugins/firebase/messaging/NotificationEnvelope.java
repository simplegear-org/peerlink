// Copyright 2026 PeerLink contributors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.firebase.messaging;

import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Bounded SDK envelope. Keys never leave Android Keystore in production. */
final class NotificationEnvelope {
  static final int MAX_BYTES = 1024 * 1024;
  private static final String PREFIX = "v1:";
  private static final byte[] AAD =
      "peerlink.flutterfire.notification-store.v1".getBytes(StandardCharsets.UTF_8);
  private static final String ALIAS = "peerlink.flutterfire.notifications.v1";

  interface Keys {
    SecretKey get(boolean allowCreate) throws Exception;
  }

  private final Keys keys;

  NotificationEnvelope(Keys keys) {
    this.keys = keys;
  }

  static NotificationEnvelope androidKeystore() {
    return new NotificationEnvelope(
        allowCreate -> {
          KeyStore store = KeyStore.getInstance("AndroidKeyStore");
          store.load(null);
          if (store.containsAlias(ALIAS)) {
            SecretKey key = (SecretKey) store.getKey(ALIAS, null);
            if (key == null) throw new GeneralSecurityException("Notification key unavailable");
            return key;
          }
          if (!allowCreate) throw new GeneralSecurityException("Notification key missing");
          KeyGenerator generator = KeyGenerator.getInstance("AES", "AndroidKeyStore");
          generator.init(
              new KeyGenParameterSpec.Builder(
                      ALIAS, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                  .setKeySize(256)
                  .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                  .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                  .setRandomizedEncryptionRequired(true)
                  .build());
          return generator.generateKey();
        });
  }

  String seal(String text, boolean allowCreate) throws Exception {
    byte[] clear = text.getBytes(StandardCharsets.UTF_8);
    try {
      if (clear.length > MAX_BYTES) throw new GeneralSecurityException("Notification size limit");
      Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
      cipher.init(Cipher.ENCRYPT_MODE, keys.get(allowCreate));
      cipher.updateAAD(AAD);
      byte[] encrypted = cipher.doFinal(clear);
      byte[] iv = cipher.getIV();
      if (iv.length != 12) throw new GeneralSecurityException("Notification nonce invalid");
      byte[] envelope = new byte[iv.length + encrypted.length];
      System.arraycopy(iv, 0, envelope, 0, iv.length);
      System.arraycopy(encrypted, 0, envelope, iv.length, encrypted.length);
      return PREFIX + Base64.encodeToString(envelope, Base64.NO_WRAP);
    } finally {
      Arrays.fill(clear, (byte) 0);
    }
  }

  String open(String text) throws Exception {
    if (!text.startsWith(PREFIX) || text.length() > 4 * ((MAX_BYTES + 30) / 3) + 8) {
      throw new GeneralSecurityException("Notification envelope invalid");
    }
    byte[] envelope = Base64.decode(text.substring(PREFIX.length()), Base64.NO_WRAP);
    if (envelope.length < 28 || envelope.length > MAX_BYTES + 28) {
      throw new GeneralSecurityException("Notification envelope size invalid");
    }
    Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
    cipher.init(Cipher.DECRYPT_MODE, keys.get(false), new GCMParameterSpec(128, envelope, 0, 12));
    cipher.updateAAD(AAD);
    byte[] clear = cipher.doFinal(envelope, 12, envelope.length - 12);
    try {
      return new String(clear, StandardCharsets.UTF_8);
    } finally {
      Arrays.fill(clear, (byte) 0);
    }
  }
}
