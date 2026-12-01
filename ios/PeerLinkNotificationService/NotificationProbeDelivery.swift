// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import Foundation
import CoreFoundation

enum NotificationBadgeValue {
  static func parse(_ raw: Any?) -> Int? {
    guard let number = raw as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      String(cString: number.objCType) != "d",
      String(cString: number.objCType) != "f",
      number.int64Value >= 0, number.int64Value <= 2147483647 else { return nil }
    return number.intValue
  }
}

/// Terminal bridge accepts only a bounded, already authenticated Dart projection.
/// It never interprets original APNs display fields as verified content.
enum NotificationVerifiedContent {
  static func parse(_ raw: Any?) -> (title: String, body: String)? {
    guard let value = raw as? [String: Any], value.count == 2,
      let title = value["title"] as? String, !title.isEmpty, title.count <= 512,
      let body = value["body"] as? String, !body.isEmpty, body.count <= 1024
    else { return nil }
    return (title, body)
  }
}

protocol NotificationProbeRunning: AnyObject {
  func start(completion: @escaping (Bool) -> Void)
  /// Requests cancellation once. Returning is not a resource-release barrier:
  /// a platform runtime may need to enqueue cleanup on its owning thread.
  func cancel()
}

enum NotificationProbeOutcome: String {
  case sqlite = "dart_sqlite_pass"
  case productionAdmission = "production_admission_pass"
  case productionCatchup = "production_catchup_pass"
  var failure: String {
    switch self {
    case .sqlite: return "dart_sqlite_fail"
    case .productionAdmission: return "production_admission_fail"
    case .productionCatchup: return "production_catchup_fail"
    }
  }
}

/// Request-local lifecycle seam, shared by the OS callback and native tests.
final class NotificationProbeDelivery<Content> {
  private let session: NotificationDeliverySession<Content>
  private let runtime: NotificationProbeRunning
  private let startLock = NSLock()
  private var started = false
  private let projectedContent: () -> Content?
  private let failedContent: () -> Content?
  private let outcome: NotificationProbeOutcome

  init(
    content: Content, runtime: NotificationProbeRunning,
    outcome: NotificationProbeOutcome = .sqlite,
    projectedContent: @escaping () -> Content? = { nil },
    failedContent: @escaping () -> Content? = { nil },
    completion: @escaping (Content, String) -> Void
  ) {
    self.runtime = runtime
    self.projectedContent = projectedContent
    self.failedContent = failedContent
    self.outcome = outcome
    session = NotificationDeliverySession(content: content, completion: completion)
    session.retainCleanup { runtime.cancel() }
  }

  func start(deadline: TimeInterval = 20) {
    startLock.lock()
    let shouldStart = !started && !session.isFinished
    started = true
    startLock.unlock()
    guard shouldStart else { return }
    let current = session
    let timer = DispatchWorkItem { [weak current] in current?.finish(reason: "dart_timeout") }
    current.retainWork(timer)
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + deadline, execute: timer)
    let projection = projectedContent
    let fallback = failedContent
    let outcome = outcome
    runtime.start { [weak current] passed in
      current?.finish(reason: passed ? outcome.rawValue : outcome.failure,
        replacement: passed ? projection() : fallback())
    }
  }

  func expire() { session.finish(reason: "os_expiry") }
  func supersede() { session.finish(reason: "superseded") }
}
