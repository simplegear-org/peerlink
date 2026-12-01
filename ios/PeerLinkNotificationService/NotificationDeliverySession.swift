// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import Foundation

/// A bounded lookup hint only. Dart must match an authenticated local message;
/// none of these values are diagnostic fields or authority to open a root.
enum NseNotificationMessageHint {
  static func extract(_ userInfo: [AnyHashable: Any],
                      diagnostics: NativeDiagnosticBuffer? = nil) -> [String: String]? {
    diagnostics?.event(.hint, .notification, .start)
    let hint = validated(userInfo)
    diagnostics?.event(.hint, .notification, hint == nil ? .deferred : .success,
      hint == nil ? .notificationTarget : .none)
    return hint
  }

  private static func validated(_ userInfo: [AnyHashable: Any]) -> [String: String]? {
    let source: [AnyHashable: Any]
    if userInfo["type"] != nil { source = userInfo }
    else if let nested = userInfo["data"] as? [AnyHashable: Any] { source = nested }
    else { return nil }
    guard let type = source["type"] as? String,
      ["direct_update", "group_update"].contains(type) else { return nil }
    if let purpose = source["purpose"] {
      guard purpose as? String == "message_wakeup" else { return nil }
    } else {
      // 3.14.3 predates purpose. Normalize only its versioned message selector;
      // this never bypasses Dart's authenticated Chat/ledger/privacy checks.
      guard source["schemaVersion"] as? String == "push-v1.1" else { return nil }
    }
    let scope = type == "group_update" ? "groupId" : "directPeerId"
    var result = ["type": type, "purpose": "message_wakeup"]
    for key in ["senderUserId", "lastSeq", scope] {
      guard let value = source[key] as? String, !value.isEmpty, value.utf8.count <= 512,
        value.trimmingCharacters(in: .whitespacesAndNewlines) == value,
        value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
      result[key] = value
    }
    return result
  }
}
#if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
import Darwin

/// File adapter of the existing native diagnostic buffer. Only a Class C,
/// lease-admitted owner supplies this root; no payload path or fallback exists.
private final class NativeProtectedDiagnosticFile {
  private let root: URL
  private let lease: AnyObject
  private let queue = DispatchQueue(label: "peerlink.nse.diagnostic-export", qos: .utility)
  private let failure: () -> Void
  init(root: URL, retaining lease: AnyObject, failure: @escaping () -> Void) {
    self.root = root; self.lease = lease; self.failure = failure
  }
  func append(_ record: [String: String]) {
    queue.async { [self] in
      // Retain the native lease until this bounded append attempt completes.
      withExtendedLifetime(lease) {
        do {
          let manager = FileManager.default
          let logs = root.appendingPathComponent("logs", isDirectory: true)
          var info = stat()
          if lstat(logs.path, &info) != 0 {
            guard errno == ENOENT else { throw CocoaError(.fileWriteNoPermission) }
            do {
              try manager.createDirectory(at: logs, withIntermediateDirectories: false,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            } catch {
              // The same admitted Dart logger may have created its directory.
              guard lstat(logs.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw error }
            }
          }
          guard lstat(logs.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileWriteNoPermission)
          }
          #if os(iOS)
          try SharedStorageProtection.requireClassC(manager.attributesOfItem(atPath: logs.path)[.protectionKey])
          #endif
          let file = logs.appendingPathComponent("app-v2.log")
          var descriptor = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
          let created = descriptor >= 0
          if descriptor < 0 && errno == EEXIST {
            descriptor = open(file.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
          }
          guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
          defer { close(descriptor) }
          guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size <= 1024 * 1024 else { throw CocoaError(.fileWriteNoPermission) }
          #if os(iOS)
          if created {
            try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path)
          }
          try SharedStorageProtection.requireClassC(manager.attributesOfItem(atPath: file.path)[.protectionKey])
          #else
          _ = created
          #endif
          var fields: [String: Any] = record
          fields["schema_version"] = 1
          var bytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
          bytes.append(10)
          guard bytes.count <= 4096 else { throw CocoaError(.fileWriteNoPermission) }
          let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress!, $0.count) }
          guard written == bytes.count else { throw CocoaError(.fileWriteNoPermission) }
        } catch { failure() }
      }
    }
  }
  #if !os(iOS)
  func flushForTesting() { queue.sync {} }
  #endif
}
#endif

/// Native adapter to DiagnosticLogger's closed wire vocabulary. Ordinary mode
/// is memory-only. Admission mode may append to the same protected app log only
/// after native Class C/lease verification; no unprotected fallback exists.
final class NativeDiagnosticRun {
  fileprivate let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}

final class NativeDiagnosticBuffer {
  enum Event: String {
    case received = "NSE_RECEIVED", admission = "NSE_ADMISSION_STARTED"
    case hint = "NSE_NOTIFICATION_HINT"
    case runtime = "NSE_RUNTIME_STARTED", content = "NSE_CONTENT_PREPARED"
    case completed = "NSE_COMPLETED", expired = "NSE_EXPIRED", fallback = "NSE_FALLBACK"
    case callback = "NATIVE_CALLBACK"
    case callkitReport = "CALLKIT_REPORT"
    case badgeSnapshot = "NSE_BADGE_SNAPSHOT", badgeApplied = "NSE_BADGE_APPLIED"
  }
  enum Stage: String { case admission, operation, notification, completion }
  enum Result: String { case start, success, failed, deferred, cancelled }
  enum Reason: String, CaseIterable {
    case none, expiration = "nse_expiration", cancelled
    case duplicateCall = "duplicate_call", blockedCaller = "blocked_caller"
    case inAppPresentation = "call_presentation_in_app"
    case focusFilter = "callkit_focus_filter"
    case remoteCancelled = "remote_cancelled", invalidEnvelope = "invalid_envelope"
    case notificationTarget = "notification_target_unavailable"
    case runtime = "native_runtime_unavailable", plugin = "plugin_unavailable"
    case workload = "native_workload_failed", storage = "storage_unavailable"
    case lease = "lease_unavailable", migration = "migration_deferred"
    case keychain = "keychain_unavailable", keychainEntitlement = "keychain_entitlement_missing"
    case keychainDenied = "keychain_access_denied", authentication = "authentication_failure"
    case integrity = "integrity_failure", configuration = "invalid_configuration"
    case root = "invalid_canonical_root", protectionMissing = "protection_attribute_missing"
    case protectionMismatch = "protection_class_mismatch", protectionInvalid = "protection_attribute_invalid"
    case permission = "permission_denied", full = "storage_full"
    case readiness = "native_readiness_missing", bridge = "native_bridge_timeout"
    case appGroup = "app_group_unavailable", reply = "native_reply_invalid"
    case rootRelative = "root_relative_path", rootLink = "root_symlink_escape"
    case rootType = "root_type_invalid", rootMissing = "root_missing"
    case foreignFile = "foreign_storage_file", notFound = "not_found"
    case databaseBusy = "database_busy", databaseLocked = "database_locked", databaseFailure = "database_failure"
    case writeFailure = "write_failure", unclassified = "unclassified_error"
    case relay = "relay_unavailable", retry = "retry_required", timeout = "network_timeout"
    var allowsVerifiedPresentation: Bool { self == .retry || self == .relay }
    static func fromDart(_ value: Any?) -> Reason {
      guard let value = value as? String, value.utf8.count <= 64 else { return .workload }
      return allCases.first { reason in
        reason.rawValue.split(separator: "_").enumerated().map { index, part in
          index == 0 ? String(part) : part.prefix(1).uppercased() + part.dropFirst()
        }.joined() == value
      } ?? .workload
    }
  }
  private let lock = NSLock()
  private let run: NativeDiagnosticRun
  private let isRunner: Bool
  private let operationID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
  private var records: [[String: String]] = []
  private let sink: ([String: String]) -> Void
  #if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
  private var protectedFile: NativeProtectedDiagnosticFile?
  private var protectedBacklog: [[String: String]] = []
  private var protectedCount = 0
  private var protectedClosed = false
  private var protectedFailureReported = false

  func enableProtectedExport(root: URL, retaining lease: AnyObject) {
    lock.lock()
    defer { lock.unlock() }
    guard !protectedClosed, protectedFile == nil else { return }
    let file = NativeProtectedDiagnosticFile(root: root, retaining: lease) { [weak self] in
      self?.reportProtectedFailure()
    }
    protectedFile = file
    for record in protectedBacklog { file.append(record) }
    protectedBacklog.removeAll()
  }
  func closeProtectedExport() {
    lock.lock()
    protectedClosed = true
    protectedFile = nil
    protectedBacklog.removeAll()
    lock.unlock()
  }
  private func reportProtectedFailure() {
    lock.lock()
    let report = !protectedFailureReported
    protectedFailureReported = true
    lock.unlock()
    guard report else { return }
    // No recursive append and no unprotected file fallback on sink failure.
    sink(context.merging(["event_code": "LOGGER_HEALTH", "component": "nse",
      "stage": "persist", "result": "failed", "reason_code": "write_failure", "level": "ERROR"]) { _, last in last })
  }
  #if !os(iOS)
  func flushProtectedExportForTesting() { protectedFile?.flushForTesting() }
  #endif
  #endif
  init(run: NativeDiagnosticRun = NativeDiagnosticRun(), isRunner: Bool = false,
    sink: @escaping ([String: String]) -> Void = { _ in }) {
    self.run = run
    self.isRunner = isRunner
    self.sink = sink
  }

  var context: [String: String] {
    ["operation_id": operationID, "run_id": run.id, "process_role": isRunner ? "runner" : "nse"]
  }
  func event(_ event: Event, _ stage: Stage, _ result: Result, _ reason: Reason = .none) {
    let record = ["event_code": event.rawValue, "stage": stage.rawValue,
      "result": result.rawValue, "reason_code": reason.rawValue]
    lock.lock()
    if records.count < 64 { records.append(record) }
    lock.unlock()
    let level = result == .failed ? "ERROR" :
      (result == .deferred || result == .cancelled ? "WARN" : "INFO")
    let exported = record.merging(context) { first, _ in first }
      .merging(["level": level, "component": isRunner ? "calls" : "nse"]) { first, _ in first }
    sink(exported)
    #if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
    var persisted = exported
    persisted["timestamp"] = ISO8601DateFormatter().string(from: Date())
    lock.lock()
    if !protectedClosed && protectedCount < 64 {
      protectedCount += 1
      if let file = protectedFile { file.append(persisted) }
      else { protectedBacklog.append(persisted) }
    }
    lock.unlock()
    #endif
  }
  func drain() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let batch = records
    records.removeAll(keepingCapacity: true)
    return ["context": context, "events": batch]
  }
}

/// A derived, atomically published admission certificate. It never opens keys
/// or databases. NSE has no Runner container access and therefore stays closed
/// to production workloads; its synthetic diagnostic path is independent.
enum StorageMigrationReadiness {
  static var isReady: Bool {
    #if PEERLINK_PRODUCTION_SHARED_STORAGE
    guard let configuration = try? SharedStorageConfiguration.fromBundle(),
      let container = try? configuration.discoverContainer(),
      let root = try? SharedStoragePaths.root(container: container, create: false) else { return false }
    return SharedStoragePaths.nativeReady(root: root)
    #else
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
      in: .userDomainMask).first else { return false }
    return isReady(at: support.appendingPathComponent("peerlink/migration/exclusive-ready-v2"))
    #endif
  }

  static func isReady(at marker: URL) -> Bool {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: marker.path),
      attributes[.type] as? FileAttributeType == .typeRegular,
      (attributes[.size] as? NSNumber)?.intValue == 8,
      let bytes = try? Data(contentsOf: marker), bytes.count == 8 else { return false }
    return bytes == Data("complete".utf8)
  }
}

/// One request owns its fallback content, completion and cancellable work.
/// The OS expiry callback and async completion may race on different threads.
final class NotificationDeliverySession<Content> {
  private let lock = NSLock()
  private var completion: ((Content, String) -> Void)?
  private var content: Content?
  private var work: [DispatchWorkItem] = []
  private var cleanup: [() -> Void] = []

  /// Terminal transition claimed; does not attest asynchronous runtime cleanup.
  var isFinished: Bool {
    lock.lock()
    defer { lock.unlock() }
    return completion == nil
  }

  func retainCleanup(_ action: @escaping () -> Void) {
    lock.lock()
    let finished = completion == nil
    if !finished { cleanup.append(action) }
    lock.unlock()
    if finished { action() }
  }

  init(content: Content, completion: @escaping (Content, String) -> Void) {
    self.content = content
    self.completion = completion
  }

  func retainWork(_ item: DispatchWorkItem) {
    lock.lock()
    let finished = completion == nil
    if !finished { work.append(item) }
    lock.unlock()
    if finished { item.cancel() }
  }

  func finish(reason: String, replacement: Content? = nil) {
    lock.lock()
    guard let callback = completion, let bestAttempt = content else {
      lock.unlock()
      return
    }
    completion = nil
    content = nil
    let pending = work
    work.removeAll()
    let actions = cleanup
    cleanup.removeAll()
    lock.unlock()
    for item in pending { item.cancel() }
    // Invoke each cancellation action once, outside the lock. An action's
    // return may mean cleanup was queued, not that native resources are freed.
    for action in actions { action() }
    callback(replacement ?? bestAttempt, reason)
  }
}
