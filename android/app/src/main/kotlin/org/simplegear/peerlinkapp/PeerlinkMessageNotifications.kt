// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

package org.simplegear.peerlinkapp

import android.content.Context
import org.simplegear.peerlink_message_notifications.PeerlinkMessageNotificationsPlugin

/** Tracks only message alerts, so reading a chat never dismisses a call alert. */
object PeerlinkMessageNotifications {
    fun remember(context: Context, chatId: String, notificationId: Int) {
        val normalizedChatId = chatId.trim()
        if (normalizedChatId.isEmpty()) {
            return
        }
        PeerlinkMessageNotificationsPlugin.remember(context, normalizedChatId, notificationId)
    }

    fun cancelForChat(context: Context, chatId: String) {
        val normalizedChatId = chatId.trim()
        if (normalizedChatId.isEmpty()) {
            return
        }
        PeerlinkMessageNotificationsPlugin.cancelForChat(context, normalizedChatId)
    }
}
