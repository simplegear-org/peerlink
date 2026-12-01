// SPDX-License-Identifier: MPL-2.0
package org.simplegear.peerlinkapp

import java.util.UUID

/** Memory-only adapter to the Dart typed logger. No disk or payload input. */
class NativeDiagnosticBuffer(private val sink: (Map<String, String>) -> Unit = {}) {
    enum class Stage(val wire: String) {
        ADMISSION("admission"), OPERATION("operation"), COMPLETION("completion")
    }
    enum class Result(val wire: String) { START("start"), SUCCESS("success"), FAILED("failed") }
    enum class Reason(val wire: String) { NONE("none"), PLUGIN_UNAVAILABLE("plugin_unavailable") }
    private val runId = token()
    private val operationId = token()
    private val records = ArrayList<Map<String, String>>()
    private fun token() = UUID.randomUUID().toString().replace("-", "")
    private fun context() = mapOf("operation_id" to operationId, "run_id" to runId, "process_role" to "runner")

    @Synchronized fun event(stage: Stage, result: Result, reason: Reason = Reason.NONE) {
        val record = mapOf("event_code" to "NATIVE_CALLBACK", "stage" to stage.wire,
            "result" to result.wire, "reason_code" to reason.wire)
        if (records.size < 64) records.add(record)
        sink(record + context() + mapOf("level" to if (result == Result.FAILED) "ERROR" else "INFO",
            "component" to "runtime"))
    }
    @Synchronized fun drain(): Map<String, Any> {
        val batch = records.toList()
        records.clear()
        return mapOf("context" to context(), "events" to batch)
    }
}
