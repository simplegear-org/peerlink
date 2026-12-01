// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_storage_protection;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;
import android.os.UserManager;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.Map;
import java.util.Set;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import org.json.JSONArray;
import org.json.JSONObject;

/** CE-only encrypted adapter for existing bounded native callback projections.
 * Does not own domain state or create a Flutter runtime. Single Android process.
 */
public final class ProtectedPreferences implements SharedPreferences {
  private static final int MAX_BYTES = 1024 * 1024;
  private static final String SEALED = "sealed_v1";
  private final SharedPreferences raw;
  private final String name;
  private final Keys keys;

  public interface Keys { SecretKey get(boolean create) throws Exception; }

  public static ProtectedPreferences open(Context context, String name) {
    if (!Arrays.asList("peerlink_access_control", "peerlink_caller_names",
        "peerlink_message_notifications", "peerlink_call_notifications",
        "peerlink_call_decline_actions", "peerlink.install_referrer.v1").contains(name)) {
      throw unavailable();
    }
    if (Build.VERSION.SDK_INT >= 24) {
      UserManager user = (UserManager) context.getSystemService(Context.USER_SERVICE);
      if (context.isDeviceProtectedStorage() || user == null || !user.isUserUnlocked()) throw unavailable();
    }
    String alias = "peerlink.native." + name + ".v1";
    return new ProtectedPreferences(context.getSharedPreferences(name, Context.MODE_PRIVATE), name,
        create -> {
          KeyStore store = KeyStore.getInstance("AndroidKeyStore");
          store.load(null);
          if (store.containsAlias(alias)) {
            SecretKey key = (SecretKey) store.getKey(alias, null);
            if (key == null) throw unavailable();
            return key;
          }
          if (!create) throw unavailable();
          KeyGenerator generator = KeyGenerator.getInstance("AES", "AndroidKeyStore");
          generator.init(new KeyGenParameterSpec.Builder(alias,
              KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
              .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
              .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
              .setRandomizedEncryptionRequired(true).build());
          return generator.generateKey();
        });
  }

  // Injection only for JVM fixtures; production always uses open().
  ProtectedPreferences(SharedPreferences raw, String name, Keys keys) {
    this.raw = raw;
    this.name = name;
    this.keys = keys;
  }

  private static IllegalStateException unavailable() {
    return new IllegalStateException("Native protected state unavailable");
  }

  private byte[] aad() { return ("peerlink.native.preferences.v1:" + name).getBytes(StandardCharsets.UTF_8); }

  private String seal(String clear, boolean create) throws Exception {
    byte[] bytes = clear.getBytes(StandardCharsets.UTF_8);
    try {
      if (bytes.length > MAX_BYTES) throw unavailable();
      Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
      cipher.init(Cipher.ENCRYPT_MODE, keys.get(create));
      cipher.updateAAD(aad());
      byte[] encrypted = cipher.doFinal(bytes), iv = cipher.getIV();
      if (iv.length != 12) throw unavailable();
      byte[] result = new byte[12 + encrypted.length];
      System.arraycopy(iv, 0, result, 0, 12);
      System.arraycopy(encrypted, 0, result, 12, encrypted.length);
      return "v1:" + Base64.encodeToString(result, Base64.NO_WRAP);
    } finally { Arrays.fill(bytes, (byte) 0); }
  }

  private String unseal(String text) throws Exception {
    if (!text.startsWith("v1:") || text.length() > 4 * ((MAX_BYTES + 30) / 3) + 8) throw unavailable();
    byte[] bytes = Base64.decode(text.substring(3), Base64.NO_WRAP);
    if (bytes.length < 28 || bytes.length > MAX_BYTES + 28) throw unavailable();
    Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
    cipher.init(Cipher.DECRYPT_MODE, keys.get(false), new GCMParameterSpec(128, bytes, 0, 12));
    cipher.updateAAD(aad());
    byte[] clear = cipher.doFinal(bytes, 12, bytes.length - 12);
    try { return new String(clear, StandardCharsets.UTF_8); }
    finally { Arrays.fill(clear, (byte) 0); }
  }

  private String encode(Map<String, ?> values) throws Exception {
    if (values.size() > 10000) throw unavailable();
    JSONObject json = new JSONObject();
    for (Map.Entry<String, ?> entry : values.entrySet()) {
      Object value = entry.getValue();
      String type;
      if (value instanceof String) type = "s";
      else if (value instanceof Set) {
        type = "ss";
        for (Object item : (Set<?>) value) if (!(item instanceof String)) throw unavailable();
        value = new JSONArray((Set<?>) value);
      } else if (value instanceof Long) type = "l";
      else if (value instanceof Integer) type = "i";
      else if (value instanceof Boolean) type = "b";
      else if (value instanceof Float) type = "f";
      else throw unavailable();
      json.put(entry.getKey(), new JSONObject().put("t", type).put("v", value));
    }
    return json.toString();
  }

  private Map<String, Object> decode(String text) throws Exception {
    JSONObject json = new JSONObject(text);
    if (json.length() > 10000) throw unavailable();
    Map<String, Object> values = new HashMap<>();
    for (Iterator<String> keys = json.keys(); keys.hasNext();) {
      String key = keys.next();
      JSONObject record = json.getJSONObject(key);
      Object value;
      switch (record.getString("t")) {
        case "s": value = record.getString("v"); break;
        case "ss":
          Set<String> set = new HashSet<>();
          JSONArray array = record.getJSONArray("v");
          for (int i = 0; i < array.length(); i++) set.add(array.getString(i));
          value = set; break;
        case "l": value = record.getLong("v"); break;
        case "i": value = record.getInt("v"); break;
        case "b": value = record.getBoolean("v"); break;
        case "f": value = (float) record.getDouble("v"); break;
        default: throw unavailable();
      }
      values.put(key, value);
    }
    return values;
  }

  private Map<String, Object> load() throws Exception {
    Map<String, ?> snapshot = raw.getAll();
    if (snapshot.containsKey(SEALED)) {
      if (snapshot.size() != 1 || !(snapshot.get(SEALED) instanceof String)) throw unavailable();
      // Recommit also retries any prior SharedPreferences memory-only failed write.
      String sealed = (String) snapshot.get(SEALED);
      Map<String, Object> result = decode(unseal(sealed));
      if (!raw.edit().putString(SEALED, sealed).commit()) throw unavailable();
      return result;
    }
    Map<String, Object> legacy = new HashMap<>(snapshot);
    if (!legacy.isEmpty() && !save(legacy, true)) throw unavailable();
    return legacy;
  }

  private boolean save(Map<String, ?> values, boolean create) throws Exception {
    String clear = encode(values), sealed = seal(clear, create);
    if (!clear.equals(unseal(sealed))) throw unavailable();
    return raw.edit().clear().putString(SEALED, sealed).commit();
  }

  @Override public Map<String, ?> getAll() {
    synchronized (raw) {
      try { return load(); } catch (Exception failure) { throw unavailable(); }
    }
  }
  private Object read(String key, Object fallback) {
    Map<String, ?> values = getAll();
    return values.containsKey(key) ? values.get(key) : fallback;
  }
  @Override public String getString(String k, String d) { return (String) read(k, d); }
  @SuppressWarnings("unchecked")
  @Override public Set<String> getStringSet(String k, Set<String> d) {
    Set<String> result = (Set<String>) read(k, d);
    return result == null ? null : new HashSet<>(result);
  }
  @Override public int getInt(String k, int d) { return (Integer) read(k, d); }
  @Override public long getLong(String k, long d) { return (Long) read(k, d); }
  @Override public float getFloat(String k, float d) { return (Float) read(k, d); }
  @Override public boolean getBoolean(String k, boolean d) { return (Boolean) read(k, d); }
  @Override public boolean contains(String k) { return getAll().containsKey(k); }
  @Override public Editor edit() { return new ProtectedEditor(); }
  @Override public void registerOnSharedPreferenceChangeListener(OnSharedPreferenceChangeListener listener) {
    throw new UnsupportedOperationException("Native projection listeners unsupported");
  }
  @Override public void unregisterOnSharedPreferenceChangeListener(OnSharedPreferenceChangeListener listener) {}

  private final class ProtectedEditor implements Editor {
    private final Map<String, Object> changes = new HashMap<>();
    private boolean clear;
    private Editor put(String k, Object v) { changes.put(k, v); return this; }
    @Override public Editor putString(String k, String v) { return put(k, v); }
    @Override public Editor putStringSet(String k, Set<String> v) { return put(k, v == null ? null : new HashSet<>(v)); }
    @Override public Editor putInt(String k, int v) { return put(k, v); }
    @Override public Editor putLong(String k, long v) { return put(k, v); }
    @Override public Editor putFloat(String k, float v) { return put(k, v); }
    @Override public Editor putBoolean(String k, boolean v) { return put(k, v); }
    @Override public Editor remove(String k) { return put(k, null); }
    @Override public Editor clear() { clear = true; return this; }
    @Override public boolean commit() {
      synchronized (raw) {
        try {
          Map<String, Object> values = load();
          if (clear) values.clear();
          for (Map.Entry<String, Object> change : changes.entrySet()) {
            if (change.getValue() == null) values.remove(change.getKey());
            else values.put(change.getKey(), change.getValue());
          }
          return save(values, !raw.contains(SEALED));
        } catch (Exception failure) { return false; }
      }
    }
    @Override public void apply() { if (!commit()) throw unavailable(); }
  }
}
