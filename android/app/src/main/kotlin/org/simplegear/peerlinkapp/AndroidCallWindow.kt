// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlinkapp

import android.app.Activity
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Color
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import androidx.core.content.ContextCompat
import org.simplegear.peerlink_message_notifications.PeerlinkCallNotificationRenderer

/** Owns only the lock-screen visibility of the existing Flutter Activity. */
internal class AndroidCallWindow(private val activity: Activity) {
    private val handler = Handler(Looper.getMainLooper())
    private var callId: String? = null
    private var lastClosedCallId: String? = null
    private var waitingForFlutter = false
    private var expiresAt = 0L
    private var cover: View? = null
    private var contentAccessibility: Int? = null
    private val expire = Runnable { if (waitingForFlutter) callId?.let(::close) }
    private val ended = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == Intent.ACTION_USER_PRESENT) {
                onResume()
                return
            }
            intent.getStringExtra(PeerlinkCallNotificationRenderer.EXTRA_CALL_ID)?.let(::close)
        }
    }

    fun attach() {
        ContextCompat.registerReceiver(
            activity,
            ended,
            IntentFilter(PeerlinkCallNotificationRenderer.END_CALL_WINDOW).apply {
                addAction(Intent.ACTION_USER_PRESENT)
            },
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
    }

    fun awaitFlutter(invite: PeerlinkCallNotificationRenderer.FullScreenCall): Boolean {
        val remaining = invite.expiresAt - SystemClock.elapsedRealtime()
        if (remaining <= 0 || invite.callId == lastClosedCallId) return false
        if (callId != null) return callId == invite.callId
        callId = invite.callId
        waitingForFlutter = true
        expiresAt = invite.expiresAt
        // Keep the rest of the app hidden until the matching call route renders.
        showCover()
        setWindowVisibility(visible = true, wakeScreen = true)
        handler.postDelayed(expire, remaining)
        return true
    }

    private fun showCover() {
        if (cover != null) return
        val content = activity.findViewById<ViewGroup>(android.R.id.content)
        contentAccessibility = content.importantForAccessibility
        content.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        cover = View(activity).apply {
            setBackgroundColor(Color.BLACK)
            isClickable = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            content.addView(
                this,
                ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            )
        }
    }

    fun presentFromFlutter(id: String): Boolean {
        if (id.isBlank() || id == lastClosedCallId ||
            (waitingForFlutter && callId != id)
        ) return false
        if (waitingForFlutter && expiresAt <= SystemClock.elapsedRealtime()) {
            close(id)
            return false
        }
        if (!waitingForFlutter && !PeerlinkAppVisibility.isForeground) return false
        callId = id
        waitingForFlutter = false
        handler.removeCallbacks(expire)
        setWindowVisibility(visible = true, wakeScreen = false)
        PeerlinkCallNotificationRenderer.showFlutterCall(activity, id)
        removeCover()
        return true
    }

    fun close(id: String): Boolean {
        if (callId != id) return false
        lastClosedCallId = id
        callId = null
        waitingForFlutter = false
        handler.removeCallbacks(expire)
        val locked = isLocked()
        if (locked) showCover()
        setWindowVisibility(visible = false, wakeScreen = false)
        PeerlinkCallNotificationRenderer.clearFlutterCall(id)
        if (!locked) removeCover()
        return true
    }

    fun onResume() {
        if (callId == null && !isLocked()) removeCover()
    }

    fun onStop() {
        if (callId == null) removeCover()
    }

    fun detach() {
        callId?.let(::close)
        removeCover()
        activity.unregisterReceiver(ended)
    }

    private fun isLocked(): Boolean =
        activity.getSystemService(KeyguardManager::class.java).isKeyguardLocked

    private fun removeCover() {
        cover?.let {
            val content = it.parent as? ViewGroup
            content?.removeView(it)
            contentAccessibility?.let { previous -> content?.importantForAccessibility = previous }
        }
        contentAccessibility = null
        cover = null
    }

    @Suppress("DEPRECATION")
    private fun setWindowVisibility(visible: Boolean, wakeScreen: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            activity.setShowWhenLocked(visible)
            activity.setTurnScreenOn(wakeScreen)
        } else {
            val show = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED
            val wake = WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            val flags = (if (visible) show else 0) or (if (wakeScreen) wake else 0)
            activity.window.setFlags(flags, show or wake)
        }
    }
}
