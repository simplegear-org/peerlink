// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import Foundation
import UserNotifications
import os.log

#if PEERLINK_NSE_ACCEPTANCE_TIMEOUT && PEERLINK_NSE_ACCEPTANCE_EXPIRY
  #error("Choose one isolated acceptance delay mode")
#endif
#if PEERLINK_NSE_ACCEPTANCE_METRICS
  import Darwin
  import os
#endif

/// Runs an isolated build-selected probe, always preserving the original alert.
final class NotificationService: UNNotificationServiceExtension {
  private let log = OSLog(subsystem: "org.simplegear.peerlinkapp", category: "nse")
  private let lock = NSLock()
  private let diagnosticRun = NativeDiagnosticRun()
  private var session: NotificationProbeDelivery<UNNotificationContent>?
  private var markerType: OSLogType {
    #if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
      return .default
    #else
      return .info
    #endif
  }

  override func didReceive(
    _ request: UNNotificationRequest,
    withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    let markerType = self.markerType
    os_log("nse_start", log: log, type: markerType)
    let started = ProcessInfo.processInfo.systemUptime
    let markerLog = log
    let diagnostics = NativeDiagnosticBuffer(run: diagnosticRun) { record in
      // Only enum fields and generated random tokens reach the OS console.
      if let bytes = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
        let encoded = String(data: bytes, encoding: .utf8) {
        os_log("%{public}@", log: markerLog,
          type: record["level"] == "ERROR" ? .error : markerType, encoded)
      }
    }
    diagnostics.event(.received, .admission, .start)
    diagnostics.event(.admission, .admission, .start)
    #if PEERLINK_NSE_PRODUCTION_CATCHUP
    let runtime = FlutterNotificationProbeRuntime(bundle: Bundle(for: NotificationService.self),
      diagnostics: diagnostics, notificationUserInfo: request.content.userInfo)
    #else
    let runtime = FlutterNotificationProbeRuntime(bundle: Bundle(for: NotificationService.self), diagnostics: diagnostics)
    #endif
    #if PEERLINK_NSE_ACCEPTANCE_METRICS
      runtime.recordAcceptance(phase: "native_entry")
    #endif
    #if PEERLINK_NSE_PRODUCTION_CATCHUP
      let outcome = NotificationProbeOutcome.productionCatchup
    #elseif PEERLINK_NSE_PRODUCTION_ADMISSION
      let outcome = NotificationProbeOutcome.productionAdmission
    #else
      let outcome = NotificationProbeOutcome.sqlite
    #endif
    let current = NotificationProbeDelivery<UNNotificationContent>(
      content: request.content,
      runtime: runtime,
      outcome: outcome,
      projectedContent: {
        #if PEERLINK_NSE_LIFECYCLE || PEERLINK_NSE_RELAY_CATCHUP || PEERLINK_NSE_PRODUCTION_CATCHUP
          guard runtime.presentation != nil || runtime.badge != nil,
            let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return nil }
          if let projection = runtime.presentation {
            content.title = projection.title
            content.subtitle = ""
            content.body = projection.body
          }
          if let badge = runtime.badge { content.badge = NSNumber(value: badge) }
          return content
        #else
          return nil
        #endif
      },
      failedContent: {
        #if PEERLINK_NSE_PRODUCTION_CATCHUP
          // A deferred envelope or unavailable relay must not hide this request's
          // exact authenticated, durably committed target. Dart only sends that
          // projection after the existing ledger/privacy/membership checks.
          let verified = runtime.completionFailure.allowsVerifiedPresentation ? runtime.presentation : nil
          guard verified != nil || runtime.badge != nil,
            let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return nil }
          if let projection = verified {
            content.title = projection.title
            content.subtitle = ""
            content.body = projection.body
          }
          if let badge = runtime.badge { content.badge = NSNumber(value: badge) }
          return content
        #else
          return nil
        #endif
      }
    ) {
      content, reason in
      // Reasons are internal constants; no payload, IDs, tokens or text.
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        runtime.recordAcceptance(phase: "terminal_\(reason)")
      #endif
      let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
      let successful = reason == outcome.rawValue
      if reason == "dart_timeout" || reason == "os_expiry" {
        diagnostics.event(.expired, .completion, .deferred, .expiration)
      }
      if !successful {
        diagnostics.event(.fallback, .notification, .deferred,
          reason == "superseded" ? .cancelled :
            (reason == "dart_timeout" || reason == "os_expiry" ? .expiration : runtime.completionFailure))
      }
      diagnostics.event(.completed, .completion,
        successful ? .success : .deferred,
        successful ? .none :
          (reason == "superseded" ? .cancelled :
            (reason == "dart_timeout" || reason == "os_expiry" ? .expiration : runtime.completionFailure)))
      if reason == "dart_timeout" || reason == "os_expiry" {
        os_log("nse_timeout elapsed_ms=%{public}d", log: markerLog, type: markerType, elapsed)
      }
      os_log(
        "nse_finish reason=%{public}@ elapsed_ms=%{public}d", log: markerLog,
        type: markerType, reason, elapsed)
      contentHandler(content)
      #if PEERLINK_NSE_PRODUCTION_CATCHUP
        if runtime.badge != nil && (reason == outcome.rawValue || reason == outcome.failure) {
          diagnostics.event(.badgeApplied, .notification, .success)
        }
      #endif
      diagnostics.event(.callback, .completion, .success)
      #if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
        diagnostics.closeProtectedExport()
      #endif
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        runtime.recordAcceptance(phase: "content_handler_returned")
      #endif
    }
    lock.lock()
    let previous = session
    session = current
    lock.unlock()
    previous?.supersede()
    #if PEERLINK_NSE_ACCEPTANCE_EXPIRY
      // Diagnostic build only: leave OS expiry observable before our backstop.
      current.start(deadline: 45)
    #else
      current.start()
    #endif
  }

  override func serviceExtensionTimeWillExpire() {
    os_log("nse_os_expiry", log: log, type: markerType)
    lock.lock()
    let current = session
    lock.unlock()
    current?.expire()
  }

  #if PEERLINK_NSE_ACCEPTANCE_METRICS
    /// Kernel-maintained process lifetime high-water marks, not sampled maxima.
    /// This code is absent from ordinary builds. Never changes task memory limits.
    static func recordMemory(log: OSLog, phase: String, request: String) {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
      let capacity = Int(count)
      let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      let peakEnd = MemoryLayout<task_vm_info_data_t>.offset(of: \.ledger_phys_footprint_peak)! + 8
      guard status == KERN_SUCCESS, Int(count) * 4 >= peakEnd,
        info.ledger_phys_footprint_peak > 0
      else {
        os_log("nse_acceptance_memory_unavailable", log: log, type: .default)
        return
      }
      os_log(
        "nse_acceptance_memory footprint=%{public}llu footprint_peak=%{public}lld rss=%{public}llu rss_peak=%{public}llu phase=%{public}@ request=%{public}@",
        log: log, type: .default, info.phys_footprint, info.ledger_phys_footprint_peak,
        info.resident_size, info.resident_size_peak, phase, request)
      // Advisory headroom for this instant, not a fixed NSE budget. Apple
      // also returns zero for non-app processes; zero cannot prove exhaustion.
      // Keep a separate marker so historical memory evidence remains readable.
      os_log(
        "nse_acceptance_headroom available=%{public}llu phase=%{public}@ request=%{public}@",
        log: log, type: .default, UInt64(os_proc_available_memory()), phase, request)
    }
  #endif
}
