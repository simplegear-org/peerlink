// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import Flutter
import Foundation
import os.log

#if PEERLINK_NSE_LIFECYCLE && !PEERLINK_NSE_ACCEPTANCE_METRICS
  #error("Lifecycle fixture requires acceptance metrics")
#endif
#if PEERLINK_NSE_PRODUCTION_CATCHUP && (!PEERLINK_PRODUCTION_SHARED_STORAGE || PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_SHARED_STORAGE_FOUNDATION || PEERLINK_NSE_LIFECYCLE || PEERLINK_NSE_RELAY_CATCHUP || PEERLINK_NSE_ACCEPTANCE_TIMEOUT || PEERLINK_NSE_ACCEPTANCE_EXPIRY)
  #error("Production catch-up requires production sharing without admission probes or fixtures")
#endif
#if PEERLINK_NSE_RELAY_CATCHUP && !PEERLINK_SHARED_STORAGE_FOUNDATION
  #error("Relay catch-up requires isolated shared storage")
#endif
#if PEERLINK_NSE_PRODUCTION_ADMISSION && (!PEERLINK_PRODUCTION_SHARED_STORAGE || PEERLINK_SHARED_STORAGE_FOUNDATION || PEERLINK_NSE_LIFECYCLE || PEERLINK_NSE_RELAY_CATCHUP || PEERLINK_NSE_ACCEPTANCE_TIMEOUT)
  #error("Production admission requires production sharing without fixtures or stalls")
#endif

/// Owns one extension-local engine and its temporary directory. Ordinary mode
/// is isolated; an explicit production gate grants existing-only admission.
/// No foreground graph or generated plugin registration is used.
final class FlutterNotificationProbeRuntime: NotificationProbeRunning {
  private let bundle: Bundle
  private let diagnostics: NativeDiagnosticBuffer
  private let notificationHint: [String: String]?
  private let log = OSLog(subsystem: "org.simplegear.peerlinkapp", category: "nse")
  private let lock = NSLock()
  private var cancelled = false
  // Engine/channel/directory are accessed only on the main queue.
  private var engine: FlutterEngine?
  private var channel: FlutterMethodChannel?
  #if PEERLINK_SHARED_STORAGE_FOUNDATION || PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
    private var sharedStorageChannel: SharedStorageChannel?
  #endif
  private var directory: URL?
  private var workflowCompleted = false
  private(set) var completionFailure: NativeDiagnosticBuffer.Reason = .workload
  #if PEERLINK_NSE_LIFECYCLE || PEERLINK_NSE_RELAY_CATCHUP || PEERLINK_NSE_PRODUCTION_CATCHUP
    // Authenticated committed Chat projection. Never included in diagnostics.
    private(set) var presentation: (title: String, body: String)?
    private(set) var badge: Int?
  #endif
  #if PEERLINK_NSE_ACCEPTANCE_METRICS
    // Ephemeral diagnostic correlation only; never the OS notification ID.
    private let acceptanceRequest = UUID().uuidString
    func recordAcceptance(phase: String) {
      NotificationService.recordMemory(log: log, phase: phase, request: acceptanceRequest)
    }
  #endif
  #if PEERLINK_NSE_ACCEPTANCE_TIMEOUT || PEERLINK_NSE_ACCEPTANCE_EXPIRY
    private var delayedResult: DispatchWorkItem?
  #endif

  init(bundle: Bundle, diagnostics: NativeDiagnosticBuffer = NativeDiagnosticBuffer(),
       notificationUserInfo: [AnyHashable: Any] = [:]) {
    self.bundle = bundle
    self.diagnostics = diagnostics
    notificationHint = NseNotificationMessageHint.extract(notificationUserInfo, diagnostics: diagnostics)
  }

  func start(completion: @escaping (Bool) -> Void) {
    DispatchQueue.main.async { [self] in
      lock.lock()
      let stopped = cancelled
      lock.unlock()
      guard !stopped, engine == nil else { return }
      #if PEERLINK_NSE_CONTAINER_FRAMEWORKS
        let frameworks = bundle.bundleURL.deletingLastPathComponent()
          .deletingLastPathComponent().appendingPathComponent("Frameworks")
        let appName = "PeerLinkNseApp.framework"
        let sqliteName = "PeerLinkNseSqlcipher.framework/PeerLinkNseSqlcipher"
      #else
        let frameworks = bundle.bundleURL.appendingPathComponent("Frameworks")
        let appName = "App.framework"
        let sqliteName = "sqlcipher.framework/sqlcipher"
      #endif
      guard let app = Bundle(url: frameworks.appendingPathComponent(appName)),
        FileManager.default.fileExists(
          atPath: app.bundleURL
            .appendingPathComponent("flutter_assets/NativeAssetsManifest.json").path),
        FileManager.default.fileExists(
          atPath:
            frameworks
            .appendingPathComponent(sqliteName).path)
      else {
        completionFailure = .plugin
        diagnostics.event(.runtime, .operation, .failed, .plugin)
        completion(false)
        return
      }
      os_log("nse_asset_ready", log: log, type: .info)
      #if !PEERLINK_NSE_LIFECYCLE
      let temporary = FileManager.default.temporaryDirectory
        .appendingPathComponent("peerlink-nse-\(UUID().uuidString)", isDirectory: true)
      #endif
      var entrypointArguments: [String] = []
      do {
        #if PEERLINK_NSE_LIFECYCLE
          // Only immutable host-generated synthetic state is staged. No App
          // Group, Keychain, Runner path, or payload-selected root is involved.
          let manager = FileManager.default
          let base = try manager.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
          let version = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as! String
          let fixture = base.appendingPathComponent("NseLifecycle-\(version)", isDirectory: true)
          if !manager.fileExists(atPath: fixture.path) {
            let stage = base.appendingPathComponent("NseLifecycle-stage-\(UUID().uuidString)")
            try manager.copyItem(at: bundle.bundleURL.appendingPathComponent("NseFixture"), to: stage)
            try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
              ofItemAtPath: stage.path)
            if let files = manager.enumerator(at: stage, includingPropertiesForKeys: nil) {
              for case let file as URL in files {
                try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                  ofItemAtPath: file.path)
              }
            }
            try manager.moveItem(at: stage, to: fixture)
          }
          directory = fixture
        #else
        try FileManager.default.createDirectory(
          at: temporary, withIntermediateDirectories: false,
          attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
          directory = temporary
          #if PEERLINK_NSE_PRODUCTION_CATCHUP
            // Native owns this engine-local staging capability. Dart must not
            // initialize Runner bindings/plugins to prepare temporary storage.
            let attributes = try FileManager.default.attributesOfItem(atPath: temporary.path)
            try SharedStorageProtection.requireClassC(attributes[.protectionKey])
          #endif
        #endif
        #if PEERLINK_NSE_PRODUCTION_CATCHUP
          entrypointArguments = [try SharedStoragePaths.canonicalExistingDirectoryPath(directory!)]
        #else
          entrypointArguments = [directory!.path]
        #endif
      } catch {
        completionFailure = .storage
        #if PEERLINK_NSE_PRODUCTION_CATCHUP
          if let protection = error as? SharedStorageError {
            switch protection {
            case .protectionMissing: completionFailure = .protectionMissing
            case .protectionMismatch: completionFailure = .protectionMismatch
            case .protectionInvalid: completionFailure = .protectionInvalid
            case .path: completionFailure = .root
            default: break
            }
          }
        #endif
        os_log("nse_probe_temp_fail", log: log, type: .error)
        diagnostics.event(.runtime, .operation, .failed, completionFailure)
        completion(false)
        return
      }
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        recordAcceptance(phase: "before_engine")
      #endif
      let project = FlutterDartProject(precompiledDartBundle: app)
      let created = FlutterEngine(
        name: "peerlink.nse.probe", project: project,
        allowHeadlessExecution: true)
      engine = created
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        recordAcceptance(phase: "engine_created")
      #endif
      let started = ProcessInfo.processInfo.systemUptime
      os_log("nse_dart_start", log: log, type: .info)
      diagnostics.event(.runtime, .operation, .start)
      guard
        created.run(
          withEntrypoint: "peerlinkNseProbe", libraryURI: nil,
          initialRoute: nil, entrypointArgs: entrypointArguments)
      else {
        completionFailure = .runtime
        os_log("nse_dart_engine_fail", log: log, type: .error)
        diagnostics.event(.runtime, .operation, .failed, .runtime)
        completion(false)
        return
      }
      // The engine requires run() before registering channel handlers.
      // Dart replies queue onto this same platform thread, so install
      // the handler here before returning to the main run loop.
      let bridge = FlutterMethodChannel(
        name: "org.simplegear.peerlinkapp/nse_probe",
        binaryMessenger: created.binaryMessenger)
      channel = bridge
      #if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
        sharedStorageChannel = SharedStorageChannel(messenger: created.binaryMessenger,
          retainLeaseUntilDispose: true, diagnostics: diagnostics)
      #elseif PEERLINK_SHARED_STORAGE_FOUNDATION
        sharedStorageChannel = SharedStorageChannel(messenger: created.binaryMessenger)
      #endif
      let markerLog = log
      os_log("nse_engine_ready", log: log, type: .info)
      diagnostics.event(.runtime, .operation, .success)
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        recordAcceptance(phase: "engine_running")
      #endif
      bridge.setMethodCallHandler { call, reply in
        #if PEERLINK_NSE_PRODUCTION_CATCHUP
        if call.method == "notificationHint" { reply(self.notificationHint); return }
        #endif
        if call.method == "diagnostics" {
          reply(self.diagnostics.drain())
          return
        }
        #if PEERLINK_NSE_LIFECYCLE || PEERLINK_NSE_RELAY_CATCHUP || PEERLINK_NSE_PRODUCTION_CATCHUP
          if call.method == "presentation", let args = call.arguments as? [String: Any],
            let title = args["title"] as? String, let body = args["body"] as? String,
            !title.isEmpty, title.count <= 512, body.count <= 1024 {
            self.lock.lock()
            let stopped = self.cancelled || self.workflowCompleted
            self.lock.unlock()
            if !stopped {
              self.presentation = (title, body)
              self.diagnostics.event(.content, .notification, .success)
            }
            reply(nil)
            return
          }
        #endif
        #if PEERLINK_NSE_LIFECYCLE
          if call.method == "pause", let args = call.arguments as? [String: Any],
            let phase = args["phase"] as? String,
            ["beforeChatCommit", "afterCommit", "relayResponse", "ledgerBeforeAck", "ackNetworkWait", "partialCiphertext", "ciphertextComplete", "ciphertextStaged", "mediaDecrypted"].contains(phase),
            let fixture = self.directory
          {
            let marker = fixture.appendingPathComponent("hold-consumed")
            if FileManager.default.fileExists(atPath: marker.path) {
              reply(nil)
            } else {
              do {
                try Data([1]).write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                os_log("nse_acceptance_pause phase=%{public}@", log: markerLog, type: .default, phase)
                // Intentionally no reply: external termination or OS expiry is
                // observed separately. Completion retains the original content.
              } catch {
                reply(FlutterError(code: "fixture", message: nil, details: nil))
              }
            }
            return
          }
        #endif
        #if PEERLINK_NSE_ACCEPTANCE_METRICS
          if call.method == "checkpoint",
            let args = call.arguments as? [String: Any],
            let phase = args["phase"] as? String,
            [
              "storageReady", "cryptoReady", "fixtureReady", "afterDecrypt", "afterCommit",
              "mediaDownload", "mediaStored", "mediaComplete", "replay", "beforeDispose",
              "afterDispose",
              "ledgerBeforeAck", "afterAck", "partialCiphertext", "ciphertextComplete", "ciphertextStaged", "mediaDecrypted",
              "beforeChatCommit", "relayResponse", "ackNetworkWait",
            ].contains(phase)
          {
            self.recordAcceptance(phase: "workload_\(phase)")
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            os_log(
              "nse_acceptance_stage phase=%{public}@ elapsed_ms=%{public}d",
              log: markerLog, type: .default, phase, elapsed)
            reply(nil)
            return
          }
        #endif
        guard call.method == "complete", let result = call.arguments as? [String: Any],
          let passed = result["passed"] as? Bool,
          let failure = result["failure"] as? String,
          ["none", "native_asset", "asset_mapping", "asset_load", "temp_io", "sqlite", "workload"]
            .contains(
              failure)
        else {
          reply(FlutterMethodNotImplemented)
          return
        }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        self.lock.lock()
        let stopped = self.cancelled || self.workflowCompleted
        self.lock.unlock()
        guard !stopped else { reply(nil); return }
        #if PEERLINK_NSE_PRODUCTION_CATCHUP
          guard result["workload"] as? String == "production_catchup" else {
            self.completionFailure = .configuration
            reply(FlutterError(code: "catchup_mode", message: nil, details: nil))
            DispatchQueue.main.async { completion(false) }
            return
          }
          os_log("nse_production_catchup passed=%{public}d elapsed_ms=%{public}d",
            log: markerLog, type: .default, passed ? 1 : 0, elapsed)
          self.completionFailure = passed ? .none : NativeDiagnosticBuffer.Reason.fromDart(result["reason"])
          self.lock.lock()
          if !self.cancelled && (passed || self.completionFailure.allowsVerifiedPresentation) {
            self.badge = NotificationBadgeValue.parse(result["badge"])
            self.presentation = NotificationVerifiedContent.parse(result["presentation"])
          } else {
            self.presentation = nil
            self.badge = nil
          }
          self.lock.unlock()
          if self.presentation != nil {
            self.diagnostics.event(.content, .notification, .success)
          } else if result["presentation"] != nil {
            self.diagnostics.event(.content, .notification, .deferred, .reply)
          }
          if self.badge != nil {
            self.diagnostics.event(.badgeSnapshot, .notification, .success)
          } else if result["badge"] != nil {
            self.diagnostics.event(.badgeSnapshot, .notification, .deferred, .reply)
          }
        #endif
        #if PEERLINK_NSE_PRODUCTION_ADMISSION
          guard result["workload"] as? String == "production_admission" else {
            self.completionFailure = .configuration
            reply(FlutterError(code: "admission_mode", message: nil, details: nil))
            DispatchQueue.main.async { completion(false) }
            return
          }
          os_log("nse_production_admission passed=%{public}d elapsed_ms=%{public}d",
            log: markerLog, type: .default, passed ? 1 : 0, elapsed)
          self.completionFailure = passed ? .none : NativeDiagnosticBuffer.Reason.fromDart(result["reason"])
          self.diagnostics.event(.admission, .admission, passed ? .success : .deferred,
            self.completionFailure)
        #endif
        #if PEERLINK_NSE_RELAY_CATCHUP
          let allowedReasons: Set<String> = ["storageUnavailable", "keychainUnavailable",
            "relayTimeout", "envelopeAuthenticationFailure", "decryptDeferred", "mediaDeferred", "nseExpiration"]
          if let reasons = result["diagnostics"] as? [String], reasons.count <= allowedReasons.count {
            for reason in Set(reasons) where allowedReasons.contains(reason) {
              os_log("nse_catchup reason=%{public}@", log: markerLog, type: .info, reason)
            }
          }
        #endif
        self.workflowCompleted = true
        #if PEERLINK_NSE_LIFECYCLE
          guard result["fixtureMode"] as? String == "NSE_RECEIVING_ONLY_V1" else {
            os_log("nse_acceptance_fixture_mode_rejected", log: markerLog, type: .default)
            reply(FlutterError(code: "fixture_mode", message: nil, details: nil))
            DispatchQueue.main.async { completion(false) }
            return
          }
        #endif
        if passed && failure == "none" && result["workload"] == nil {
          os_log("nse_sqlite_pass", log: markerLog, type: .info)
        }
        #if PEERLINK_NSE_ACCEPTANCE_METRICS
          if let workload = result["workload"] as? String,
            ["W1", "W2", "W3", "W4", "W5", "W6", "W7", "W8", "W9"].contains(workload)
          {
            os_log(
              "nse_acceptance_workload name=%{public}@ passed=%{public}d elapsed_ms=%{public}d",
              log: markerLog, type: .default, workload, passed ? 1 : 0, elapsed)
          }
        #endif
        os_log(
          "nse_dart_result passed=%{public}d failure=%{public}@ elapsed_ms=%{public}d",
          log: markerLog, type: .info, passed ? 1 : 0, failure, elapsed)
        reply(nil)
        #if PEERLINK_NSE_ACCEPTANCE_METRICS
          self.recordAcceptance(phase: "dart_result")
        #endif
        #if PEERLINK_NSE_ACCEPTANCE_TIMEOUT || PEERLINK_NSE_ACCEPTANCE_EXPIRY
          // Isolated build-time stall after synthetic SQLite close. Payloads
          // cannot select this mode; production builds have no pending result.
          let delayed = DispatchWorkItem { completion(passed) }
          self.delayedResult = delayed
          os_log("nse_acceptance_hold seconds=60", log: markerLog, type: .info)
          DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: delayed)
        #else
          // Tear down on the next main turn, outside the channel handler.
          DispatchQueue.main.async { completion(passed) }
        #endif
      }
    }
  }

  func cancel() {
    lock.lock()
    guard !cancelled else {
      lock.unlock()
      return
    }
    cancelled = true
    lock.unlock()
    let stop = { [self] in
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        recordAcceptance(phase: "before_cleanup")
      #endif
      #if PEERLINK_NSE_ACCEPTANCE_TIMEOUT || PEERLINK_NSE_ACCEPTANCE_EXPIRY
        delayedResult?.cancel()
        delayedResult = nil
      #endif
      channel?.setMethodCallHandler(nil)
      channel = nil
      engine?.destroyContext()
      engine = nil
      #if PEERLINK_SHARED_STORAGE_FOUNDATION || PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
        sharedStorageChannel = nil
      #endif
      #if PEERLINK_NSE_LIFECYCLE
        let cleaned = true
      #else
        var cleaned = true
      #endif
      if let owned = directory {
        #if !PEERLINK_NSE_LIFECYCLE
        do {
          // Only the unique probe-owned root, including interrupted
          // probe DB artifacts; never an externally supplied path.
          try FileManager.default.removeItem(at: owned)
        } catch {
          cleaned = false
          os_log("nse_probe_cleanup_fail", log: log, type: .error)
        }
        #else
          // Recoverable synthetic state survives engine/process teardown.
          _ = owned
        #endif
        directory = nil
      }
      os_log("nse_dart_stopped cleanup=%{public}d", log: log, type: .info, cleaned ? 1 : 0)
      #if PEERLINK_NSE_ACCEPTANCE_METRICS
        recordAcceptance(phase: "after_cleanup")
      #endif
    }
    // Cancellation admission is synchronous and idempotent; resource teardown
    // remains owned by main. There is one cleanup attempt and no waiting/retry
    // loop here, but neither main-queue scheduling nor destroyContext has a
    // guaranteed wall-clock bound. OS exit may preempt deferred cleanup.
    // Completion must not depend on a synchronous engine join, including when
    // success/failure arrives on main. Queue one teardown attempt and return
    // original content first; OS kill may preempt the attempt entirely.
    DispatchQueue.main.async { [self] in
      if !workflowCompleted, let bridge = channel {
        #if PEERLINK_NSE_ACCEPTANCE_METRICS
          recordAcceptance(phase: "native_cancel_sent")
        #endif
        bridge.invokeMethod("cancel", arguments: nil) { result in
          #if PEERLINK_NSE_ACCEPTANCE_METRICS
            if result as? Bool == true {
              self.recordAcceptance(phase: "dart_cancel_received")
            }
          #endif
        }
        // Cooperative cancellation is best effort. Keep the isolate alive for
        // bounded settling, without delaying original-content completion. Main
        // scheduling/native SQL/crypto and destroyContext have no hard bound.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: stop)
      } else {
        stop()
      }
    }
  }
}
