// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

package org.simplegear.peerlinkapp

import android.content.Context

/** Compatibility wrapper; the plugin owns call notification bookkeeping. */
object PeerlinkCallNotifications {
    fun cancelAll(context: Context) {
        org.simplegear.peerlink_message_notifications.PeerlinkCallNotificationRenderer.cancelAll(context)
    }
}
