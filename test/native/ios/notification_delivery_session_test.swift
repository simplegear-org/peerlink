// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import Foundation

@main
struct NotificationDeliverySessionTests {
  static func main() {
    for reason in NativeDiagnosticBuffer.Reason.allCases {
      precondition(reason.allowsVerifiedPresentation == (reason == .retry || reason == .relay))
    }
    let hint: [AnyHashable: Any] = ["type": "direct_update", "purpose": "message_wakeup",
      "lastSeq": "synthetic-message", "senderUserId": "synthetic-sender", "directPeerId": "synthetic-recipient"]
    precondition(NseNotificationMessageHint.extract(hint)?.count == 5)
    precondition(NseNotificationMessageHint.extract(["data": hint])?.count == 5)
    precondition(NseNotificationMessageHint.extract(hint.merging(["lastSeq": ""]) { _, last in last }) == nil)
    precondition(NseNotificationMessageHint.extract(hint.merging(["purpose": "control_wakeup"]) { _, last in last }) == nil)
    precondition(NseNotificationMessageHint.extract(hint.merging(["lastSeq": String(repeating: "x", count: 513)]) { _, last in last }) == nil)
    for group in [false, true] {
      let legacy: [AnyHashable: Any] = ["type": group ? "group_update" : "direct_update",
        "schemaVersion": "push-v1.1", "lastSeq": "PRIVATE_CANARY_MESSAGE",
        "senderUserId": "PRIVATE_CANARY_SENDER",
        group ? "groupId" : "directPeerId": "PRIVATE_CANARY_SCOPE"]
      var records = [[String: String]]()
      let diagnostics = NativeDiagnosticBuffer { records.append($0) }
      let normalized = NseNotificationMessageHint.extract(legacy, diagnostics: diagnostics)
      precondition(normalized?.count == 5 && normalized?["purpose"] == "message_wakeup")
      precondition(NseNotificationMessageHint.extract(["data": legacy]) == normalized)
      precondition(records.map { $0["result"]! } == ["start", "success"])
      precondition(records.allSatisfy { $0["event_code"] == "NSE_NOTIFICATION_HINT" })
      precondition(Set(records.map { $0["operation_id"]! }).count == 1)
      precondition(!String(describing: records).contains("PRIVATE_CANARY"))
      for invalid in [
        legacy.merging(["purpose": "control_wakeup"]) { _, last in last },
        legacy.merging(["purpose": "call"]) { _, last in last },
        legacy.merging(["purpose": NSNull()]) { _, last in last },
        legacy.merging(["schemaVersion": "push-v0"]) { _, last in last },
        legacy.merging(["lastSeq": ""]) { _, last in last },
        legacy.merging(["senderUserId": "bad\nvalue"]) { _, last in last },
        legacy.merging(["type": "account_membership_update"]) { _, last in last },
      ] {
        precondition(NseNotificationMessageHint.extract(invalid, diagnostics: diagnostics) == nil)
        precondition(records.last?["reason_code"] == "notification_target_unavailable")
      }
      var incomplete = legacy
      incomplete.removeValue(forKey: "schemaVersion")
      precondition(NseNotificationMessageHint.extract(incomplete) == nil)
      incomplete = legacy
      incomplete.removeValue(forKey: group ? "groupId" : "directPeerId")
      precondition(NseNotificationMessageHint.extract(incomplete) == nil)
    }
    let counterLock = NSLock()
    var calls = 0
    var delivered = ""
    let session = NotificationDeliverySession(content: "original alert") { content, _ in
      counterLock.lock()
      calls += 1
      delivered = content
      counterLock.unlock()
    }
    let pending = DispatchWorkItem {}
    session.retainWork(pending)
    DispatchQueue.concurrentPerform(iterations: 100) { index in
      session.finish(reason: index % 2 == 0 ? "os_expiry" : "passthrough")
    }
    precondition(calls == 1, "Concurrent expiry/work must finish exactly once")
    precondition(delivered == "original alert", "Fallback must preserve the alert")
    precondition(pending.isCancelled, "Finishing must cancel retained work")
    let late = DispatchWorkItem {}
    session.retainWork(late)
    precondition(late.isCancelled, "Work registered after expiry must be cancelled")

    var expiryContent: String?
    let expiring = NotificationDeliverySession(content: "best attempt") { content, _ in
      expiryContent = content
    }
    expiring.finish(reason: "os_expiry")
    expiring.finish(reason: "deadline")
    precondition(expiryContent == "best attempt")
    // Completion may re-enter without deadlocking.
    var reentrant: NotificationDeliverySession<String>?
    reentrant = NotificationDeliverySession(content: "alert") { _, _ in
      reentrant?.finish(reason: "duplicate")
    }
    reentrant?.finish(reason: "passthrough")
    print("NotificationDeliverySession: PASS (race, fallback, cancellation, reentrancy)")
  }
}
