// SPDX-License-Identifier: MPL-2.0
import Foundation

private let CXErrorDomainIncomingCall = "fixture"
private enum CXErrorCodeIncomingCallError { enum Code: Int { case callUUIDAlreadyExists = 2 } }
private enum HandleType { case generic }
private struct CXHandle { let type: HandleType; let value: String }
private final class CXCallUpdate {
  var localizedCallerName: String?
  var remoteHandle: CXHandle?
  var hasVideo = false
}
private enum EndReason { case failed }
private final class UIApplication {
  enum State { case active, inactive, background }
  static let shared = UIApplication()
  var applicationState: State = .background
}
private struct CXAnswerCallAction { let call: UUID }
private struct CXTransaction { let action: CXAnswerCallAction }
private final class TestCallController {
  var answers: [UUID] = []
  func request(_ transaction: CXTransaction, completion: @escaping (Error?) -> Void) {
    answers.append(transaction.action.call)
    completion(nil)
  }
}
private final class AccessControlChannel {
  static let shared = AccessControlChannel()
  func isBlocked(peerId: String) -> Bool { peerId == "blocked" }
}
private final class TestProvider {
  var reported: [UUID] = []
  var ended: [UUID] = []
  var reply: ((Error?) -> Void)?
  func reportNewIncomingCall(with id: UUID, update: CXCallUpdate, completion: @escaping (Error?) -> Void) {
    assert(reply == nil)
    reported.append(id)
    reply = completion
  }
  func reportCall(with id: UUID, endedAt: Date, reason: EndReason) { ended.append(id) }
}
private final class Bridge {
  let provider = TestProvider()
  var activeCallByUuid: [UUID: [String: String]] = [:]
  var callUuidByCallId: [String: UUID] = [:]
  var events: [[String: Any]] = []
  var handoffs = 0
  var remoteEnds: [String] = []
  let diagnosticRun = NativeDiagnosticRun()
  var eventSink: (([String: Any]) -> Void)? = nil
  var pendingEvents: [[String: Any]] = []
  let callController = TestCallController()
  func uuid(for id: String) -> UUID {
    if let existing = callUuidByCallId[id] { return existing }
    let uuid = UUID()
    callUuidByCallId[id] = uuid
    return uuid
  }
  func endSystemCall(callId: String) { remoteEnds.append(callId) }
  func emit(_ payload: [String: Any]) { events.append(payload) }
  func handoffVoipPayload(_ payload: [AnyHashable: Any]) { handoffs += 1 }

  // INSERT RUNNER REPORT METHODS

  func signal(_ payload: [AnyHashable: Any]) {
    reportIncomingCall(payload: payload)
  }
  func owns(_ callId: String, peerId: String) -> Bool {
    ownsIncomingPresentation(callId: callId, peerId: peerId)
  }
  func acceptInApp(_ callId: String, peerId: String) {
    syncAcceptedIncomingCall(callId: callId, peerId: peerId)
  }

  func push(_ payload: [AnyHashable: Any], required: Bool, expected: NativeDiagnosticBuffer.Reason,
            error: Error? = nil, expectFailure: Bool = false) {
    var completions = 0
    reportIncomingCall(payload: payload, mustReport: required) { reason, reportError in
      assert(reason == expected && (reportError != nil) == expectFailure)
      completions += 1
    }
    if let reply = provider.reply {
      assert(completions == 0)
      provider.reply = nil
      reply(error)
      let deadline = Date().addingTimeInterval(1)
      while completions == 0 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
      }
    } else {
      assert(!required)
    }
    assert(completions == 1)
  }
}

@main struct VoipReportTests {
  static func main() {
    let bridge = Bridge()
    let invite = ["type": "call_invite", "callId": "known", "callerUserId": "caller"]
    bridge.push(invite, required: true, expected: .none)
    let original = bridge.provider.reported[0]
    let duplicate = NSError(domain: CXErrorDomainIncomingCall, code: 2)
    bridge.push(invite, required: true, expected: .duplicateCall, error: duplicate)
    bridge.push(invite, required: false, expected: .duplicateCall)
    assert(bridge.provider.reported == [original, original] && bridge.provider.ended.isEmpty)
    bridge.push(["type": "moderation_policy"], required: true, expected: .invalidEnvelope)
    bridge.push(["callId": "blocked-call", "callerUserId": "blocked"], required: true, expected: .blockedCaller)
    bridge.push(["type": "call_end"], required: true, expected: .remoteCancelled)
    assert(bridge.remoteEnds.isEmpty)
    bridge.push(["callId": "known", "callerUserId": "caller", "mediaType": "end"],
                required: false, expected: .remoteCancelled)
    assert(bridge.remoteEnds == ["known"])
    assert(bridge.provider.ended == Array(bridge.provider.reported.dropFirst(2)))
    assert(bridge.events.filter { $0["type"] as? String == "call_incoming" }.count == 1 && bridge.handoffs == 2)
    bridge.push(["callId": "denied", "callerUserId": "caller"], required: true, expected: .none,
                error: NSError(domain: CXErrorDomainIncomingCall, code: 3), expectFailure: true)
    assert(bridge.callUuidByCallId["denied"] == nil)
    assert(bridge.events.filter { $0["type"] as? String == "call_incoming" }.count == 1)

    UIApplication.shared.applicationState = .active
    let foreground = Bridge()
    let incoming = ["type": "call_invite", "callId": "foreground", "callerUserId": "caller"]
    foreground.signal(incoming)
    assert(foreground.provider.reported.isEmpty && foreground.callUuidByCallId.isEmpty)
    foreground.push(incoming, required: false, expected: .inAppPresentation)
    assert(foreground.provider.reported.isEmpty && foreground.handoffs == 1)
    assert(!foreground.owns("foreground", peerId: "caller"))
    foreground.push(incoming, required: true, expected: .none)
    assert(foreground.provider.reported.count == 1)
    assert(foreground.owns("foreground", peerId: "caller"))
    assert(!foreground.owns("foreground", peerId: "other"))
    foreground.push(incoming, required: true, expected: .duplicateCall, error: duplicate)
    assert(foreground.provider.reported[0] == foreground.provider.reported[1])
    foreground.acceptInApp("foreground", peerId: "caller")
    foreground.acceptInApp("foreground", peerId: "caller")
    assert(foreground.callController.answers == [foreground.provider.reported[0]])
    assert(foreground.events.contains { $0["type"] as? String == "incoming_presentation_changed" })

    UIApplication.shared.applicationState = .background
    let background = Bridge()
    background.push(incoming, required: false, expected: .none)
    assert(background.provider.reported.count == 1)
  }
}
