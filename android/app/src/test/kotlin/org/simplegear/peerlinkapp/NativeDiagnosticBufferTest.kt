// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlinkapp

import org.junit.Assert.*
import org.junit.Test

class NativeDiagnosticBufferTest {
    @Test fun boundedHandoffNeverExposesCallbackPayloads() {
        val console = mutableListOf<Map<String, String>>()
        val buffer = NativeDiagnosticBuffer { console.add(it) }
        for (stage in NativeDiagnosticBuffer.Stage.values()) {
            for (result in NativeDiagnosticBuffer.Result.values()) {
                buffer.event(stage, result, NativeDiagnosticBuffer.Reason.PLUGIN_UNAVAILABLE)
            }
        }
        val batch = buffer.drain()
        @Suppress("UNCHECKED_CAST")
        val context = batch["context"] as Map<String, String>
        assertTrue(context.getValue("run_id").matches(Regex("[0-9a-f]{32}")))
        assertEquals(1, console.map { it["operation_id"] }.toSet().size)
        assertEquals(1, console.map { it["run_id"] }.toSet().size)
        assertTrue((buffer.drain()["events"] as List<*>).isEmpty())
        repeat(100) { buffer.event(NativeDiagnosticBuffer.Stage.OPERATION, NativeDiagnosticBuffer.Result.START) }
        assertEquals(64, (buffer.drain()["events"] as List<*>).size)
        val canaries = listOf("PeerID-CANARY", "plaintext-CANARY", "Bearer token-CANARY",
            "PRIVATE KEY-CANARY", "https://10.11.12.13/CANARY", "v=0 SDP-CANARY",
            "ice-ufrag:CANARY", "/private/CANARY", "keychain-item-CANARY", "Exception CANARY")
        for (canary in canaries) assertFalse(console.toString().contains(canary))
        for (record in console) assertEquals(setOf("event_code", "stage", "result", "reason_code",
            "operation_id", "run_id", "process_role", "level", "component"), record.keys)
    }
}
