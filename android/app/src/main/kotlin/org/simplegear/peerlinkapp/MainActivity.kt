// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

package org.simplegear.peerlinkapp

import android.Manifest
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.provider.CallLog
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerStateListener
import com.android.installreferrer.api.InstallReferrerClient.InstallReferrerResponse
import java.io.File
import java.io.FileOutputStream
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.simplegear.peerlink_message_notifications.PeerlinkCallNotificationRenderer

class MainActivity : FlutterActivity() {
    private val callWindow = AndroidCallWindow(this)
    private val diagnostics = NativeDiagnosticBuffer { record ->
        val encoded = org.json.JSONObject(record).toString()
        if (record["level"] == "ERROR") Log.e("PeerLinkDiagnostic", encoded)
        else Log.i("PeerLinkDiagnostic", encoded)
    }
    private val methodChannelName = "peerlink/deep_links/methods"
    private val eventChannelName = "peerlink/deep_links/events"
    private val callLogMethodChannelName = "peerlink/android_call_log/methods"
    private val messageNotificationsMethodChannelName = "peerlink/android_message_notifications/methods"
    private val callerNamesMethodChannelName = "peerlink/android_caller_names/methods"
    private val mediaThumbnailMethodChannelName = "peerlink/media_thumbnail/methods"
    private val accessControlMethodChannelName = "peerlink/access_control/methods"
    private val writeCallLogRequestCode = 7301
    private val installReferrerPreferences = "peerlink.install_referrer.v1"
    private val installReferrerTokenKey = "invite_token"
    private val installReferrerHandledKey = "handled"
    private val messageNotificationChatIdExtra = "peerlink.message_notification.chat_id"
    private var initialLink: String? = null
    private var eventSink: EventChannel.EventSink? = null
    private var pendingLink: String? = null
    private var pendingCallLogWrite: PendingCallLogWrite? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        val launch = intent
        val invite = PeerlinkCallNotificationRenderer.admitFullScreenCall(this, launch)
        if (launch?.action == PeerlinkCallNotificationRenderer.PRESENT_CALL) {
            if (invite != null) initialLink = launch.dataString
            setIntent(Intent(launch).setData(null))
        }
        super.onCreate(savedInstanceState)
        callWindow.attach()
        if (invite != null) callWindow.awaitFlutter(invite)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        diagnostics.event(NativeDiagnosticBuffer.Stage.ADMISSION, NativeDiagnosticBuffer.Result.START)
        super.configureFlutterEngine(flutterEngine)
        diagnostics.event(NativeDiagnosticBuffer.Stage.ADMISSION, NativeDiagnosticBuffer.Result.SUCCESS)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "peerlink/native_diagnostics")
            .setMethodCallHandler { call, result ->
                if (call.method == "drain") result.success(diagnostics.drain())
                else result.notImplemented()
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "peerlink/startup_diagnostics")
            .setMethodCallHandler { call, result ->
                val marker = call.arguments as? String
                val format = Regex("""\[startup_diag\] stage=(ui_shell:(create|ready)|network_runtime:(start|done)|network_capabilities:bind:(start|done)) platform=android pid=\d+ isolate=[A-Za-z0-9_-]+ engine=foreground monotonic_us=\d+ rss_bytes=(\d+|unavailable)""")
                if (call.method == "mark" && marker != null && marker.length <= 384 && format.matches(marker)) {
                    Log.i("PeerLinkStartup", marker)
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, methodChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialLink" -> result.success(initialLink)
                    "getInstallReferrerInviteToken" -> getInstallReferrerInviteToken(result)
                    "markInstallReferrerInviteTokenHandled" -> markInstallReferrerInviteTokenHandled(call.arguments, result)
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "peerlink/android_call_window/methods")
            .setMethodCallHandler { call, result ->
                val id = call.arguments as? String
                if (id.isNullOrBlank()) {
                    result.success(false)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "present" -> result.success(callWindow.presentFromFlutter(id))
                    "close" -> result.success(callWindow.close(id))
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, callLogMethodChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "recordCall" -> recordCallLog(call.arguments, result)
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, messageNotificationsMethodChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "cancelAllMessageNotifications" -> {
                        val chatId = call.arguments as? String
                        if (chatId.isNullOrBlank()) {
                            result.error("invalid_chat_id", "A chat ID is required", null)
                            return@setMethodCallHandler
                        }
                        runOnWorker(result) {
                            PeerlinkMessageNotifications.cancelForChat(this, chatId)
                            null
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, callerNamesMethodChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "syncCallerNames" -> {
                        val names = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                        runOnWorker(result) {
                            PeerlinkCallerNames.sync(this, names)
                            null
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, mediaThumbnailMethodChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "generateImageThumbnail" -> Thread {
                        val generated = generateImageThumbnail(call.arguments)
                        runOnUiThread {
                            result.success(generated)
                        }
                    }.start()
                    "generateVideoThumbnail" -> Thread {
                        val generated = generateVideoThumbnail(call.arguments)
                        runOnUiThread {
                            result.success(generated)
                        }
                    }.start()
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, accessControlMethodChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "syncBlockedPeers" -> {
                        val rawPeers = call.arguments as? List<*> ?: emptyList<Any>()
                        runOnWorker(result) {
                            val peers = rawPeers.mapNotNull { it as? String }
                            PeerlinkAccessControl.syncBlockedPeers(this, peers)
                            null
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventChannelName)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    pendingLink?.let {
                        events?.success(it)
                        pendingLink = null
                    }
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            })

        captureInitialLink(intent)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != writeCallLogRequestCode) {
            return
        }
        val pending = pendingCallLogWrite ?: return
        pendingCallLogWrite = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            pending.result.success(false)
            return
        }
        writeCallLogAsync(pending.payload, pending.result)
    }

    override fun onResume() {
        super.onResume()
        callWindow.onResume()
        diagnostics.event(NativeDiagnosticBuffer.Stage.OPERATION, NativeDiagnosticBuffer.Result.START)
        PeerlinkAppVisibility.markForeground()
    }

    override fun onPause() {
        diagnostics.event(NativeDiagnosticBuffer.Stage.COMPLETION, NativeDiagnosticBuffer.Result.SUCCESS)
        PeerlinkAppVisibility.markBackground()
        super.onPause()
    }

    override fun onStop() {
        super.onStop()
        callWindow.onStop()
    }

    override fun onNewIntent(intent: Intent) {
        val fullScreen = intent.action == PeerlinkCallNotificationRenderer.PRESENT_CALL
        val link = if (fullScreen) {
            val invite = PeerlinkCallNotificationRenderer.admitFullScreenCall(this, intent)
            if (invite != null && callWindow.awaitFlutter(invite)) intent.dataString else null
        } else {
            extractDeepLink(intent)
        }
        val forwarded = if (fullScreen) Intent(intent).setData(null) else intent
        super.onNewIntent(forwarded)
        setIntent(forwarded)
        if (link == null) return
        eventSink?.success(link) ?: run {
            pendingLink = link
        }
    }

    override fun onDestroy() {
        callWindow.detach()
        super.onDestroy()
    }

    private fun captureInitialLink(intent: Intent?) {
        if (initialLink != null) {
            return
        }
        initialLink = extractDeepLink(intent)
    }

    private fun extractDeepLink(intent: Intent?): String? {
        val notificationChatId = intent
            ?.getStringExtra(messageNotificationChatIdExtra)
            ?.trim()
            .orEmpty()
        if (notificationChatId.isNotEmpty()) {
            return Uri.Builder()
                .scheme("peerlink")
                .authority("chat")
                .appendQueryParameter("chatId", notificationChatId)
                .build()
                .toString()
        }
        if (intent?.action != Intent.ACTION_VIEW) {
            return null
        }
        val uri = intent.data ?: return null
        if (isSupportedPeerlinkUri(uri) || isSupportedWebDeepLink(uri)) {
            return uri.toString()
        }
        return null
    }

    private fun getInstallReferrerInviteToken(result: MethodChannel.Result) {
        runOnWorker(result) { readInstallReferrerInviteToken() }
    }

    private fun readInstallReferrerInviteToken(): String? {
        val preferences = org.simplegear.peerlink_storage_protection.ProtectedPreferences.open(this, installReferrerPreferences)
        if (preferences.getBoolean(installReferrerHandledKey, false)) {
            return null
        }
        preferences.getString(installReferrerTokenKey, null)?.let {
            return it
        }
        val client = InstallReferrerClient.newBuilder(this).build()
        val completed = java.util.concurrent.CountDownLatch(1)
        val response = java.util.concurrent.atomic.AtomicInteger(-1)
        try {
            client.startConnection(object : InstallReferrerStateListener {
                override fun onInstallReferrerSetupFinished(responseCode: Int) {
                    response.set(responseCode)
                    completed.countDown()
                }

                override fun onInstallReferrerServiceDisconnected() {
                    completed.countDown()
                }
            })
            if (!completed.await(10, java.util.concurrent.TimeUnit.SECONDS) ||
                response.get() != InstallReferrerResponse.OK) return null
            val token = extractInviteToken(client.installReferrer.installReferrer)
            if (token != null) {
                preferences.edit().putString(installReferrerTokenKey, token).apply()
            }
            return token
        } finally {
            client.endConnection()
        }
    }

    private fun markInstallReferrerInviteTokenHandled(
        arguments: Any?,
        result: MethodChannel.Result,
    ) {
        runOnWorker(result) {
            val token = arguments as? String
            val preferences = org.simplegear.peerlink_storage_protection.ProtectedPreferences.open(this, installReferrerPreferences)
            if (token != null && token == preferences.getString(installReferrerTokenKey, null)) {
                preferences.edit()
                    .putBoolean(installReferrerHandledKey, true)
                    .remove(installReferrerTokenKey)
                    .apply()
            }
            null
        }
    }

    private fun extractInviteToken(referrer: String?): String? {
        val token = Uri.parse("https://peerlink.local/?${referrer.orEmpty()}")
            .getQueryParameter("invite_token")
            ?: return null
        return token.takeIf { it.matches(Regex("^[A-Za-z0-9_-]{22,128}\\$")) }
    }

    private fun isSupportedPeerlinkUri(uri: Uri): Boolean {
        if (uri.scheme != "peerlink") {
            return false
        }
        return when (uri.host) {
            "invite", "pair", "config", "call" -> true
            else -> false
        }
    }

    private fun isSupportedWebDeepLink(uri: Uri): Boolean {
        if (uri.scheme != "https" && uri.scheme != "http") {
            return false
        }
        val host = uri.host ?: return false
        if (host != "simplegear.org" && host != "simplegear-org.github.io") {
            return false
        }
        if (hasSupportedDeepLinkPath(uri.pathSegments)) {
            return true
        }
        val fragmentUri = fragmentUri(uri) ?: return false
        return hasSupportedDeepLinkPath(fragmentUri.pathSegments)
    }

    private fun hasSupportedDeepLinkPath(pathSegments: List<String>): Boolean {
        return pathSegments.any {
            it == "invite" || it == "pair" || it == "config" || it == "i"
        }
    }

    private fun fragmentUri(uri: Uri): Uri? {
        val fragment = uri.fragment?.trim().orEmpty()
        if (fragment.isEmpty()) {
            return null
        }
        if (!fragment.startsWith("/") &&
            !fragment.contains("://") &&
            fragment.contains("=")
        ) {
            return Uri.parse("https://peerlink.local/?$fragment")
        }
        val normalized = if (fragment.startsWith("/")) {
            "https://peerlink.local$fragment"
        } else {
            fragment
        }
        return Uri.parse(normalized)
    }

    private fun recordCallLog(arguments: Any?, result: MethodChannel.Result) {
        val payload = arguments as? Map<*, *> ?: run {
            result.success(false)
            return
        }
        if (!hasWriteCallLogPermission()) {
            pendingCallLogWrite?.result?.success(false)
            pendingCallLogWrite = PendingCallLogWrite(payload, result)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                requestPermissions(
                    arrayOf(Manifest.permission.WRITE_CALL_LOG),
                    writeCallLogRequestCode
                )
            } else {
                result.success(false)
            }
            return
        }
        writeCallLogAsync(payload, result)
    }

    private fun writeCallLogAsync(
        payload: Map<*, *>,
        result: MethodChannel.Result,
    ) {
        runOnWorker(result) { insertCallLog(payload) }
    }

    private fun <T> runOnWorker(
        result: MethodChannel.Result,
        action: () -> T,
    ) {
        Thread {
            val value = try {
                action()
            } catch (_: Exception) {
                runOnUiThread {
                    result.error("native_operation_failed", "Native operation unavailable", null)
                }
                return@Thread
            }
            runOnUiThread { result.success(value) }
        }.start()
    }

    private fun hasWriteCallLogPermission(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
            checkSelfPermission(Manifest.permission.WRITE_CALL_LOG) ==
                PackageManager.PERMISSION_GRANTED
    }

    private fun insertCallLog(payload: Map<*, *>): Boolean {
        return try {
            val peerId = payload["peerId"] as? String ?: ""
            val contactName = payload["contactName"] as? String ?: peerId
            val direction = payload["direction"] as? String ?: ""
            val status = payload["status"] as? String ?: ""
            val startedAtMs = (payload["startedAtMs"] as? Number)?.toLong()
                ?: System.currentTimeMillis()
            val durationSeconds = (payload["durationSeconds"] as? Number)?.toLong() ?: 0L
            val values = ContentValues().apply {
                put(CallLog.Calls.NUMBER, peerId.ifBlank { contactName })
                put(CallLog.Calls.CACHED_NAME, contactName.ifBlank { peerId })
                put(CallLog.Calls.DATE, startedAtMs)
                put(CallLog.Calls.DURATION, durationSeconds)
                put(CallLog.Calls.TYPE, callLogType(direction, status))
                put(CallLog.Calls.NEW, if (status == "missed") 1 else 0)
            }
            contentResolver.insert(CallLog.Calls.CONTENT_URI, values) != null
        } catch (_: SecurityException) {
            false
        } catch (_: Throwable) {
            false
        }
    }

    private fun generateVideoThumbnail(arguments: Any?): Boolean {
        val payload = arguments as? Map<*, *> ?: return false
        val source = payload["sourcePath"] as? String ?: return false
        val destination = payload["destinationPath"] as? String ?: return false
        val width = (payload["maxWidth"] as? Number)?.toInt() ?: 640
        val height = (payload["maxHeight"] as? Number)?.toInt() ?: 440
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(source)
            val durationMs = retriever.extractMetadata(
                MediaMetadataRetriever.METADATA_KEY_DURATION
            )?.toLongOrNull() ?: 0L
            var fallback: Bitmap? = null
            for (ms in listOf(200L, 700L, 1500L, 3000L)) {
                if (durationMs > 0 && ms >= durationMs) continue
                val frame = retriever.getFrameAtTime(
                    ms * 1000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC
                ) ?: continue
                fallback?.recycle()
                fallback = frame
                val sample = Bitmap.createScaledBitmap(frame, 16, 16, true)
                var visible = 0
                for (y in 0 until 16) for (x in 0 until 16) {
                    val pixel = sample.getPixel(x, y)
                    if (android.graphics.Color.red(pixel) +
                        android.graphics.Color.green(pixel) +
                        android.graphics.Color.blue(pixel) > 75) visible++
                }
                sample.recycle()
                if (visible > 8) break
            }
            val frame = fallback ?: return false
            val scaled = scaleBitmap(frame, width, height)
            File(destination).parentFile?.mkdirs()
            val saved = FileOutputStream(destination).use {
                scaled.compress(Bitmap.CompressFormat.JPEG, 76, it)
            }
            if (scaled != frame) scaled.recycle()
            frame.recycle()
            saved
        } catch (_: Exception) {
            false
        } finally {
            retriever.release()
        }
    }

    private fun generateImageThumbnail(arguments: Any?): Boolean {
        val payload = arguments as? Map<*, *> ?: return false
        val sourcePath = payload["sourcePath"] as? String ?: return false
        val destinationPath = payload["destinationPath"] as? String ?: return false
        val maxWidth = (payload["maxWidth"] as? Number)?.toInt() ?: 640
        val maxHeight = (payload["maxHeight"] as? Number)?.toInt() ?: 440
        return try {
            val bounds = BitmapFactory.Options().apply {
                inJustDecodeBounds = true
            }
            BitmapFactory.decodeFile(sourcePath, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
                return false
            }
            val options = BitmapFactory.Options().apply {
                inSampleSize = imageSampleSize(bounds.outWidth, bounds.outHeight, maxWidth, maxHeight)
            }
            val decoded = BitmapFactory.decodeFile(sourcePath, options) ?: return false
            val oriented = orientBitmap(decoded, sourcePath)
            val scaled = scaleBitmap(oriented, maxWidth, maxHeight)
            File(destinationPath).parentFile?.mkdirs()
            FileOutputStream(destinationPath).use { output ->
                scaled.compress(Bitmap.CompressFormat.JPEG, 76, output)
            }
            if (scaled != oriented) {
                scaled.recycle()
            }
            if (oriented != decoded) {
                oriented.recycle()
            }
            decoded.recycle()
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun orientBitmap(bitmap: Bitmap, sourcePath: String): Bitmap {
        val orientation = try {
            ExifInterface(sourcePath).getAttributeInt(
                ExifInterface.TAG_ORIENTATION,
                ExifInterface.ORIENTATION_NORMAL
            )
        } catch (_: Exception) {
            ExifInterface.ORIENTATION_NORMAL
        }
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(270f)
                matrix.postScale(-1f, 1f)
            }
            else -> return bitmap
        }
        return try {
            Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
        } catch (_: Exception) {
            bitmap
        }
    }

    private fun imageSampleSize(width: Int, height: Int, maxWidth: Int, maxHeight: Int): Int {
        var sample = 1
        var nextWidth = width / 2
        var nextHeight = height / 2
        while (nextWidth / sample >= maxWidth && nextHeight / sample >= maxHeight) {
            sample *= 2
        }
        return sample.coerceAtLeast(1)
    }

    private fun scaleBitmap(bitmap: Bitmap, maxWidth: Int, maxHeight: Int): Bitmap {
        val width = bitmap.width
        val height = bitmap.height
        if (width <= 0 || height <= 0) {
            return bitmap
        }
        val scale = minOf(maxWidth.toFloat() / width.toFloat(), maxHeight.toFloat() / height.toFloat(), 1f)
        if (scale >= 1f) {
            return bitmap
        }
        return Bitmap.createScaledBitmap(
            bitmap,
            (width * scale).toInt().coerceAtLeast(1),
            (height * scale).toInt().coerceAtLeast(1),
            true
        )
    }

    private fun callLogType(direction: String, status: String): Int {
        if (status == "missed") {
            return CallLog.Calls.MISSED_TYPE
        }
        if (direction == "outgoing") {
            return CallLog.Calls.OUTGOING_TYPE
        }
        return CallLog.Calls.INCOMING_TYPE
    }

    private data class PendingCallLogWrite(
        val payload: Map<*, *>,
        val result: MethodChannel.Result
    )
}
