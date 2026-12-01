// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin

@main struct NseProtectedDiagnosticExportTests {
  static func main() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("nse-export-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    var lease: SharedStorageLease? = try SharedStorageLease(container: root, exclusive: true)
    let buffer = NativeDiagnosticBuffer()
    buffer.event(.received, .admission, .start)
    _ = NseNotificationMessageHint.extract(["type": "direct_update",
      "schemaVersion": "push-v1.1", "lastSeq": "PRIVATE_CANARY_MESSAGE",
      "senderUserId": "PRIVATE_CANARY_SENDER", "directPeerId": "PRIVATE_CANARY_RECIPIENT"],
      diagnostics: buffer)
    let file = root.appendingPathComponent("logs/app-v2.log")
    assert(!fm.fileExists(atPath: file.path))
    buffer.enableProtectedExport(root: root, retaining: lease!)
    lease = nil
    buffer.event(.completed, .completion, .success)
    buffer.event(.callback, .completion, .success)
    buffer.flushProtectedExportForTesting()
    do { _ = try SharedStorageLease(container: root, exclusive: false); fatalError("Lease released before export") } catch {}
    let text = try String(contentsOf: file, encoding: .utf8)
    let records = try text.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    assert(records.count == 5)
    assert(records.filter { $0["event_code"] as? String == "NSE_NOTIFICATION_HINT" }
      .compactMap { $0["result"] as? String } == ["start", "success"])
    assert(!text.contains("PRIVATE_CANARY"))
    assert(records.allSatisfy { $0["schema_version"] as? Int == 1 && $0["process_role"] as? String == "nse" })
    assert(Set(records.map { $0["operation_id"] as! String }).count == 1)
    assert(Set(records.map { $0["run_id"] as! String }).count == 1)
    assert(!text.contains(root.path))
    buffer.closeProtectedExport()
    let released = try SharedStorageLease(container: root, exclusive: false)
    released.release()
    buffer.event(.completed, .completion, .failed, .workload)
    let afterClose = try String(contentsOf: file, encoding: .utf8)
    assert(afterClose == text)

    // Runtime SH export keeps its lifetime lease without excluding Runner SH.
    let sharedRoot = root.appendingPathComponent("shared-runtime")
    try fm.createDirectory(at: sharedRoot, withIntermediateDirectories: false)
    var sharedLease: SharedStorageLease? = try SharedStorageLease(container: sharedRoot, exclusive: false)
    let sharedBuffer = NativeDiagnosticBuffer()
    sharedBuffer.enableProtectedExport(root: sharedRoot, retaining: sharedLease!)
    sharedLease = nil
    let runnerLease = try SharedStorageLease(container: sharedRoot, exclusive: false)
    sharedBuffer.event(.completed, .completion, .success)
    sharedBuffer.flushProtectedExportForTesting()
    do { _ = try SharedStorageLease(container: sharedRoot, exclusive: true); fatalError("EX admitted during SH export") } catch {}
    runnerLease.release()
    do { _ = try SharedStorageLease(container: sharedRoot, exclusive: true); fatalError("Export lost its SH lease") } catch {}
    sharedBuffer.closeProtectedExport()
    let exclusiveAfterExport = try SharedStorageLease(container: sharedRoot, exclusive: true)
    exclusiveAfterExport.release()

    // A symlink sink fails closed once, without touching outside bytes.
    let failureRoot = root.appendingPathComponent("failure")
    try fm.createDirectory(at: failureRoot.appendingPathComponent("logs"), withIntermediateDirectories: true)
    let sentinel = root.appendingPathComponent("PRIVATE_CANARY")
    try Data("PRIVATE_CANARY".utf8).write(to: sentinel)
    try fm.createSymbolicLink(at: failureRoot.appendingPathComponent("logs/app-v2.log"), withDestinationURL: sentinel)
    let lock = NSLock()
    var health = 0
    let failing = NativeDiagnosticBuffer { record in
      lock.lock(); defer { lock.unlock() }
      if record["event_code"] == "LOGGER_HEALTH" {
        assert(record["reason_code"] == "write_failure")
        assert(!String(describing: record).contains("PRIVATE_CANARY"))
        health += 1
      }
    }
    let held = try SharedStorageLease(container: failureRoot, exclusive: true)
    failing.enableProtectedExport(root: failureRoot, retaining: held)
    for _ in 0..<8 { failing.event(.completed, .completion, .success) }
    failing.flushProtectedExportForTesting()
    assert(health == 1)
    let preserved = try String(contentsOf: sentinel, encoding: .utf8)
    assert(preserved == "PRIVATE_CANARY")
    failing.closeProtectedExport()
    held.release()

    let cappedRoot = root.appendingPathComponent("capped")
    try fm.createDirectory(at: cappedRoot, withIntermediateDirectories: false)
    let capped = NativeDiagnosticBuffer()
    for _ in 0..<128 { capped.event(.received, .admission, .start) }
    let cappedLease = try SharedStorageLease(container: cappedRoot, exclusive: true)
    capped.enableProtectedExport(root: cappedRoot, retaining: cappedLease)
    capped.flushProtectedExportForTesting()
    let lines = try String(contentsOf: cappedRoot.appendingPathComponent("logs/app-v2.log"), encoding: .utf8)
    assert(lines.split(separator: "\n").count == 64)
    capped.closeProtectedExport()
    cappedLease.release()
    print("NSE protected export: PASS (correlation, bounded writes, retained lease, symlink failure, no secrets)")
  }
}
