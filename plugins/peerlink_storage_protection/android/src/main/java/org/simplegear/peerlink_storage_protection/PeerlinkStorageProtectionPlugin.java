// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlink_storage_protection;

import android.content.Context;
import android.os.Build;
import android.os.UserManager;
import java.io.File;
import java.io.IOException;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/** CE-only platform gate. No Activity, private-state copy, keys or runtime. */
public final class PeerlinkStorageProtectionPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
  private Context context;
  private MethodChannel channel;

  @Override public void onAttachedToEngine(FlutterPluginBinding binding) {
    context = binding.getApplicationContext();
    channel = new MethodChannel(binding.getBinaryMessenger(), "org.simplegear.peerlink/storage_protection");
    channel.setMethodCallHandler(this);
  }

  @Override public void onDetachedFromEngine(FlutterPluginBinding binding) {
    channel.setMethodCallHandler(null);
    channel = null;
    context = null;
  }

  @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
    if (!call.method.equals("prepare")) { result.notImplemented(); return; }
    try {
      if (Build.VERSION.SDK_INT >= 24) {
        UserManager users = (UserManager) context.getSystemService(Context.USER_SERVICE);
        if (context.isDeviceProtectedStorage() || users == null || !users.isUserUnlocked()) {
          result.error("storage_unavailable", "Credential storage is unavailable", null);
          return;
        }
      }
      String path = call.argument("path");
      File expected = new File(context.getFilesDir(), "peerlink");
      File root = path == null ? null : new File(path);
      if (root == null || Boolean.TRUE.equals(call.argument("temporary")) ||
          !root.getAbsolutePath().equals(expected.getAbsolutePath()) ||
          !root.getCanonicalPath().equals(new File(context.getFilesDir().getCanonicalFile(), "peerlink").getAbsolutePath())) {
        throw new IOException("Invalid storage root");
      }
      if (!Boolean.TRUE.equals(call.argument("verifyOnly")) &&
          Boolean.TRUE.equals(call.argument("create")) && !root.isDirectory() && !root.mkdirs()) {
        throw new IOException("Cannot create storage root");
      }
      if ((root.exists() && !root.isDirectory()) ||
          (Boolean.TRUE.equals(call.argument("requireExisting")) && !root.isDirectory())) {
        throw new IOException("Storage root unavailable");
      }
      // Existing bounded platform projections must also retire plaintext after
      // an update, even when no call/notification uses them during this run.
      if (Boolean.TRUE.equals(call.argument("migrateNativeProjections")) &&
          !Boolean.TRUE.equals(call.argument("requireExisting")) &&
          !Boolean.TRUE.equals(call.argument("verifyOnly"))) {
        for (String name : new String[] {"peerlink_access_control", "peerlink_caller_names",
            "peerlink_message_notifications", "peerlink_call_notifications",
            "peerlink_call_decline_actions", "peerlink.install_referrer.v1"}) {
          ProtectedPreferences.open(context, name).getAll();
        }
      }
      result.success(true);
    } catch (IOException | SecurityException | IllegalStateException error) {
      result.error("storage_unavailable", "Canonical storage is unavailable", null);
    }
  }
}
