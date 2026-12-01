// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import Foundation

final class FakeNotificationProbe: NotificationProbeRunning {
  var callback: ((Bool) -> Void)?
  var starts = 0
  private let lock = NSLock()
  private var cancelCount = 0
  var cancels: Int {
    lock.lock()
    defer { lock.unlock() }
    return cancelCount
  }
  func start(completion: @escaping (Bool) -> Void) {
    starts += 1
    callback = completion
  }
  func cancel() {
    lock.lock()
    cancelCount += 1
    lock.unlock()
  }
}

@main
struct NotificationProbeDeliveryTests {
  static func main() {
    let verified = NotificationVerifiedContent.parse(["title": "Sender", "body": "Message"])
    precondition(verified?.title == "Sender" && verified?.body == "Message")
    for raw: Any? in [nil, "Text", ["title": "Sender"], ["title": "", "body": "Message"],
      ["title": "Sender", "body": ""], ["title": "Sender", "body": String(repeating: "a", count: 1025)],
      ["title": "Sender", "body": "Message", "extra": "untrusted"]] {
      precondition(NotificationVerifiedContent.parse(raw) == nil)
    }
    precondition(NotificationBadgeValue.parse(NSNumber(value: 0)) == 0)
    precondition(NotificationBadgeValue.parse(NSNumber(value: 7)) == 7)
    precondition(NotificationBadgeValue.parse(NSNumber(value: 2147483647)) == 2147483647)
    for reason in [NativeDiagnosticBuffer.Reason.retry, .relay, .storage, .cancelled, .expiration] {
      for expires in [false, true] {
        let runtime = FakeNotificationProbe()
        var values: [String] = []
        let delivery = NotificationProbeDelivery(content: "original", runtime: runtime,
          outcome: .productionCatchup,
          failedContent: { reason.allowsVerifiedPresentation ? "verified local + badge" : nil }
        ) { value, _ in values.append(value) }
        delivery.start()
        if expires { delivery.expire() }
        runtime.callback?(false)
        runtime.callback?(true)
        precondition(values == [!expires && reason.allowsVerifiedPresentation ? "verified local + badge" : "original"])
        precondition(runtime.cancels == 1)
      }
    }
    for raw: Any? in [nil, "7", true, NSNumber(value: -1), NSNumber(value: 2147483648 as Int64),
      NSNumber(value: 1.5), NSNumber(value: Double.nan), NSNumber(value: Double.infinity)] {
      precondition(NotificationBadgeValue.parse(raw) == nil)
    }
    // A confirmed snapshot may update only badge when the exact text target is
    // already read/missing. Expiry/supersede never invokes this fallback.
    for mode in ["success", "target_missing", "expiry", "supersede"] {
      let runtime = FakeNotificationProbe()
      var values: [String] = []
      let delivery = NotificationProbeDelivery(content: "original", runtime: runtime,
        outcome: .productionCatchup,
        projectedContent: { "verified text + badge 0" },
        failedContent: { "original text + badge 0" }) { value, _ in values.append(value) }
      delivery.start()
      if mode == "expiry" { delivery.expire() }
      if mode == "supersede" { delivery.supersede() }
      runtime.callback?(mode == "success")
      runtime.callback?(true)
      precondition(values == [mode == "success" ? "verified text + badge 0" :
        mode == "target_missing" ? "original text + badge 0" : "original"])
      precondition(runtime.cancels == 1)
    }
    precondition(NativeDiagnosticBuffer.Reason.fromDart("keychainAccessDenied") == .keychainDenied)
    precondition(NativeDiagnosticBuffer.Reason.fromDart("leaseUnavailable") == .lease)
    precondition(NativeDiagnosticBuffer.Reason.fromDart("rootSymlinkEscape") == .rootLink)
    precondition(NativeDiagnosticBuffer.Reason.fromDart("PRIVATE_CANARY") == .workload)
    var nativeRecords: [[String: String]] = []
    let diagnostics = NativeDiagnosticBuffer { nativeRecords.append($0) }
    diagnostics.event(.received, .admission, .start)
    diagnostics.event(.expired, .completion, .deferred, .expiration)
    let batch = diagnostics.drain()
    precondition((batch["events"] as! [[String: String]]).count == 2)
    precondition((diagnostics.drain()["events"] as! [[String: String]]).isEmpty)
    precondition(nativeRecords[0]["operation_id"] == nativeRecords[1]["operation_id"])
    precondition(nativeRecords[0]["run_id"]!.count == 32)
    precondition(nativeRecords[0]["operation_id"] != NativeDiagnosticBuffer().context["operation_id"])
    for _ in 0..<100 { diagnostics.event(.runtime, .operation, .failed, .plugin) }
    precondition((diagnostics.drain()["events"] as! [[String: String]]).count == 64)
    let encoded = String(data: try! JSONSerialization.data(withJSONObject: nativeRecords), encoding: .utf8)!
    for canary in ["PeerID-CANARY", "plaintext-CANARY", "Bearer token-CANARY",
      "PRIVATE KEY-CANARY", "https://10.11.12.13/CANARY", "v=0 SDP-CANARY",
      "ice-ufrag:CANARY", "/private/CANARY", "keychain-item-CANARY", "Exception CANARY"] {
      precondition(!encoded.contains(canary))
    }
    for expires in [false, true] {
      let runtime = FakeNotificationProbe()
      var values: [String] = []
      let projected = NotificationProbeDelivery(content: "original", runtime: runtime,
        projectedContent: { "verified synthetic preview" }) { value, _ in values.append(value) }
      projected.start()
      if expires { projected.expire() }
      runtime.callback?(true)
      runtime.callback?(true)
      projected.expire()
      precondition(values == [expires ? "original" : "verified synthetic preview"])
      precondition(runtime.cancels == 1)
    }
    for passed in [true, false] {
      let catchupRuntime = FakeNotificationProbe()
      var catchupCompletions = 0
      let catchup = NotificationProbeDelivery(content: "original", runtime: catchupRuntime,
        outcome: .productionCatchup, projectedContent: { "verified preview" }) { value, result in
        precondition(value == (passed ? "verified preview" : "original"))
        precondition(result == (passed ? "production_catchup_pass" : "production_catchup_fail"))
        catchupCompletions += 1
      }
      catchup.start()
      catchupRuntime.callback?(passed)
      catchup.expire()
      catchupRuntime.callback?(!passed)
      precondition(catchupCompletions == 1 && catchupRuntime.cancels == 1)
      let admissionRuntime = FakeNotificationProbe()
      var admissionCompletions = 0
      let admission = NotificationProbeDelivery(content: "original", runtime: admissionRuntime,
        outcome: .productionAdmission) { value, result in
        precondition(value == "original")
        precondition(result == (passed ? "production_admission_pass" : "production_admission_fail"))
        admissionCompletions += 1
      }
      admission.start()
      admissionRuntime.callback?(passed)
      admission.expire()
      admissionRuntime.callback?(!passed)
      precondition(admissionCompletions == 1 && admissionRuntime.cancels == 1)
      let runtime = FakeNotificationProbe()
      var completions = 0
      var reason = ""
      let delivery = NotificationProbeDelivery(content: "original", runtime: runtime) {
        value, result in
        precondition(value == "original")
        completions += 1
        reason = result
      }
      delivery.start()
      delivery.start()
      precondition(runtime.starts == 1)
      runtime.callback?(passed)
      runtime.callback?(!passed)
      delivery.expire()
      precondition(completions == 1 && runtime.cancels == 1)
      precondition(reason == (passed ? "dart_sqlite_pass" : "dart_sqlite_fail"))
    }
    let expiring = FakeNotificationProbe()
    var expiryCalls = 0
    let expiry = NotificationProbeDelivery(content: "best attempt", runtime: expiring) {
      value, reason in
      precondition(value == "best attempt" && reason == "os_expiry")
      expiryCalls += 1
    }
    expiry.start()
    expiry.expire()
    expiring.callback?(true)
    expiry.expire()
    precondition(expiryCalls == 1 && expiring.cancels == 1)

    let timingOut = FakeNotificationProbe()
    let finished = DispatchSemaphore(value: 0)
    let timeout = NotificationProbeDelivery(content: "original", runtime: timingOut) {
      value, reason in
      precondition(value == "original" && reason == "dart_timeout")
      finished.signal()
    }
    timeout.start(deadline: 0.01)
    precondition(finished.wait(timeout: .now() + 2) == .success)
    timingOut.callback?(true)
    precondition(finished.wait(timeout: .now() + 0.03) == .timedOut)
    precondition(timingOut.cancels == 1)

    let neverStarted = FakeNotificationProbe()
    let early = NotificationProbeDelivery(content: "original", runtime: neverStarted) { _, _ in }
    early.expire()
    early.start()
    precondition(neverStarted.starts == 0 && neverStarted.cancels == 1)

    // The old callback owns only its old session, even after replacement.
    let oldRuntime = FakeNotificationProbe()
    let newRuntime = FakeNotificationProbe()
    var oldCalls = 0
    var newCalls = 0
    let old = NotificationProbeDelivery(content: "old", runtime: oldRuntime) { value, reason in
      precondition(value == "old" && reason == "superseded")
      oldCalls += 1
    }
    let new = NotificationProbeDelivery(content: "new", runtime: newRuntime) { value, reason in
      precondition(value == "new" && reason == "dart_sqlite_pass")
      newCalls += 1
    }
    old.start()
    old.supersede()
    new.start()
    oldRuntime.callback?(true)
    old.start()
    precondition(newCalls == 0 && oldRuntime.starts == 1)
    newRuntime.callback?(true)
    precondition(oldCalls == 1 && newCalls == 1)
    precondition(oldRuntime.cancels == 1 && newRuntime.cancels == 1)

    for timeoutRace in [false, true] {
      for _ in 0..<100 {
        let runtime = FakeNotificationProbe()
        let countLock = NSLock()
        var count = 0
        let done = DispatchSemaphore(value: 0)
        let racing = NotificationProbeDelivery(content: "original", runtime: runtime) {
          value, reason in
          precondition(value == "original")
          precondition(
            ["dart_sqlite_pass", "dart_timeout", "os_expiry", "superseded"].contains(reason))
          countLock.lock()
          count += 1
          countLock.unlock()
          done.signal()
        }
        racing.start(deadline: timeoutRace ? 0 : 20)
        DispatchQueue.concurrentPerform(iterations: 4) { index in
          switch index {
          case 0: runtime.callback?(true)
          case 1: racing.expire()
          case 2: racing.supersede()
          default: racing.start()
          }
        }
        precondition(done.wait(timeout: .now() + 2) == .success)
        racing.expire()
        countLock.lock()
        precondition(count == 1)
        countLock.unlock()
        precondition(runtime.cancels == 1)
      }
    }
    // Ten overlapping request-local sessions: each retains only its own content
    // and cleanup. This is native race evidence, not physical APNs concurrency.
    let burstLock = NSLock()
    var counts = Array(repeating: 0, count: 10)
    let runtimes = (0..<10).map { _ in FakeNotificationProbe() }
    let deliveries = (0..<10).map { index in
      NotificationProbeDelivery(content: index, runtime: runtimes[index]) { value, _ in
        precondition(value == index)
        burstLock.lock()
        counts[index] += 1
        burstLock.unlock()
      }
    }
    for delivery in deliveries { delivery.start() }
    DispatchQueue.concurrentPerform(iterations: 40) { index in
      let request = index % 10
      switch index / 10 {
      case 0: runtimes[request].callback?(true)
      case 1: deliveries[request].expire()
      case 2: deliveries[request].supersede()
      default: deliveries[request].start()
      }
    }
    precondition(counts.allSatisfy { $0 == 1 })
    precondition(runtimes.allSatisfy { $0.starts == 1 && $0.cancels == 1 })
    print("NotificationProbeDelivery: PASS (success, failure, timeout, OS expiry, replay, cleanup)")
  }
}
