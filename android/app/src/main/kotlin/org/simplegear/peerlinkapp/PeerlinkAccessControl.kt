// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

package org.simplegear.peerlinkapp

import android.content.Context
import org.simplegear.peerlink_storage_protection.ProtectedPreferences

object PeerlinkAccessControl {
    private const val PREFS_NAME = "peerlink_access_control"
    private const val BLOCKED_PEERS_KEY = "blocked_peers"

    fun syncBlockedPeers(context: Context, peerIds: List<String>) {
        val normalized = peerIds
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .toSet()
        ProtectedPreferences.open(context, PREFS_NAME)
            .edit()
            .putStringSet(BLOCKED_PEERS_KEY, normalized)
            .apply()
    }

    fun isBlocked(context: Context, peerId: String): Boolean {
        val normalized = peerId.trim()
        if (normalized.isEmpty()) {
            return false
        }
        return try {
            val peers = ProtectedPreferences.open(context, PREFS_NAME)
                .getStringSet(BLOCKED_PEERS_KEY, emptySet()) ?: emptySet()
            peers.contains(normalized)
        } catch (_: RuntimeException) {
            android.util.Log.w("PeerLinkAccess", "Native access policy unavailable")
            true
        }
    }
}
