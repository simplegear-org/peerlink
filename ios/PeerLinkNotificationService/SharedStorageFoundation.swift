// SPDX-License-Identifier: MPL-2.0
import Foundation
import Security
import Darwin
#if PEERLINK_SIMULATOR_STORAGE_TEST
#if !DEBUG || !targetEnvironment(simulator)
#error("Simulator storage testing requires a Debug Simulator build")
#endif
#endif
#if canImport(Flutter)
import Flutter
#endif

/// Closed policy for preparation EX, existing SH and admission-only existing EX.
struct SharedStorageAcquirePolicy {
  let exclusive: Bool
  let createRoot: Bool
  let requireReady: Bool
  init(requireReady: Bool, existingExclusive: Any?) throws {
    guard existingExclusive == nil || existingExclusive is Bool else { throw SharedStorageError.configuration }
    let existing = existingExclusive as? Bool == true
    guard !existing || requireReady else { throw SharedStorageError.configuration }
    self.requireReady = requireReady
    exclusive = !requireReady || existing
    createRoot = !requireReady
  }

  /// Production catch-up shares the lifetime lease with Runner. Immutable
  /// admission-only still requires EX; neither retained mode may prepare roots.
  func requireRetainedAdmission(allowShared: Bool) throws {
    guard requireReady && !createRoot && (exclusive || allowShared) else {
      throw SharedStorageError.configuration
    }
  }
}

/// Build-owned configuration only. No defaults, payload paths or production GO.
struct SharedStorageConfiguration {
  let appGroup: String
  let keychainGroup: String

  init(values: [String: Any]) throws {
    guard let appGroup = values["appGroup"] as? String,
          let keychainGroup = values["keychainGroup"] as? String,
          appGroup.range(of: #"\Agroup\.[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)+\z"#,
                         options: .regularExpression) != nil,
          keychainGroup.range(of: #"\A[A-Z0-9]{10}\.[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)+\z"#,
                              options: .regularExpression) != nil else {
      throw SharedStorageError.configuration
    }
    self.appGroup = appGroup
    self.keychainGroup = keychainGroup
    #if PEERLINK_PRODUCTION_SHARED_STORAGE
    guard appGroup == "group.org.simplegear.peerlinkapp",
      String(keychainGroup.dropFirst(10)) == ".org.simplegear.peerlinkapp" else {
      throw SharedStorageError.configuration
    }
    #endif
  }

  static func fromBundle(_ bundle: Bundle = .main) throws -> SharedStorageConfiguration {
    #if PEERLINK_SIMULATOR_STORAGE_TEST
    guard bundle.object(forInfoDictionaryKey: "PeerLinkSimulatorStorageTest") as? String == "YES",
      bundle.object(forInfoDictionaryKey: "PeerLinkSimulatorStorageConfiguration") as? String == "Debug",
      _isDebugAssertConfiguration() else { throw SharedStorageError.configuration }
    #endif
    guard let values = bundle.object(forInfoDictionaryKey: "PeerLinkSharedStorage") as? [String: Any] else {
      throw SharedStorageError.configuration
    }
    return try SharedStorageConfiguration(values: values)
  }

  func discoverContainer(fileManager: FileManager = .default) throws -> URL {
    // Foundation enforces this process's signed App Group entitlement. Never
    // derive a sandbox UUID or substitute the private container on failure.
    guard let container = fileManager.containerURL(
      forSecurityApplicationGroupIdentifier: appGroup) else { throw SharedStorageError.entitlement }
    return container.resolvingSymlinksInPath()
  }
}

enum SharedStorageError: Error {
  case configuration, entitlement, path, busy, keychain, missing, conflict
  case protectionMissing, protectionMismatch, protectionInvalid
  case keychainEntitlement, keychainDenied
}

/// Only known Foundation representations are accepted; never stringify Any.
enum SharedStorageProtection {
  static func requireClassC(_ value: Any?) throws {
    guard let value = value else {
      #if PEERLINK_SIMULATOR_STORAGE_TEST
      // OS protection is UNVERIFIED in this opt-in synthetic build. A known
      // weaker class or malformed attribute is still a denial.
      return
      #else
      throw SharedStorageError.protectionMissing
      #endif
    }
    let raw = (value as? FileProtectionType)?.rawValue ?? value as? String
    guard let raw = raw else { throw SharedStorageError.protectionInvalid }
    guard [FileProtectionType.complete.rawValue, FileProtectionType.completeUnlessOpen.rawValue,
      FileProtectionType.completeUntilFirstUserAuthentication.rawValue, FileProtectionType.none.rawValue].contains(raw)
      else { throw SharedStorageError.protectionInvalid }
    guard raw == FileProtectionType.completeUntilFirstUserAuthentication.rawValue else {
      throw SharedStorageError.protectionMismatch
    }
  }

  static var verification: String {
    #if PEERLINK_SIMULATOR_STORAGE_TEST
    return "simulated"
    #else
    return "class_c"
    #endif
  }
}

enum SharedStorageFailureStage: String {
  case configuration, container, lease, root, protection, readiness, keychain, release
}

/// Closed channel envelope. No NSError descriptions, paths, accounts or tokens.
enum SharedStorageFailure {
  static func details(_ error: Error, stage: SharedStorageFailureStage) -> [String: String] {
    let reason: String
    var observedStage = stage
    if let known = error as? SharedStorageError {
      switch known {
      case .configuration: reason = "invalid_configuration"
      case .entitlement: reason = "app_group_unavailable"
      case .path: reason = "invalid_canonical_root"
      case .busy: reason = "lease_unavailable"
      case .keychain: reason = "keychain_unavailable"
      case .keychainEntitlement: reason = "keychain_entitlement_missing"
      case .keychainDenied: reason = "keychain_access_denied"
      case .missing: reason = "migration_deferred"
      case .conflict: reason = "integrity_failure"
      case .protectionMissing: reason = "protection_attribute_missing"; observedStage = .protection
      case .protectionMismatch: reason = "protection_class_mismatch"; observedStage = .protection
      case .protectionInvalid: reason = "protection_attribute_invalid"; observedStage = .protection
      }
    } else {
      let failure = error as NSError
      if (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC)) ||
        (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError) {
        reason = "storage_full"
      } else if (failure.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(failure.code)) ||
        (failure.domain == NSCocoaErrorDomain &&
          [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(failure.code)) {
        reason = "permission_denied"
      } else if stage == .root &&
        ((failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) ||
         (failure.domain == NSCocoaErrorDomain &&
          [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code))) {
        reason = "root_missing"
      } else {
        reason = "storage_unavailable"
      }
    }
    return ["stage": observedStage.rawValue, "reason_code": reason]
  }

  static func requireKeychainSuccess(_ status: OSStatus) throws {
    if status == errSecMissingEntitlement { throw SharedStorageError.keychainEntitlement }
    if status == errSecInteractionNotAllowed || status == errSecAuthFailed {
      throw SharedStorageError.keychainDenied
    }
    guard status == errSecSuccess else { throw SharedStorageError.keychain }
  }
}

/// Serialize admission on the original inode, then retain only a FIFO read
/// descriptor. Readers survive suspension and vanish on close/process death.
/// A nonblocking writer probe observes a live reader without sending any data.
final class SharedStorageLease {
  private var descriptor: Int32 = -1
  private let gatePath: String
  private let fence: String
  private let writers: String
  private let readers: String
  private static let flags = O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC

  init(container: URL, exclusive: Bool = true) throws {
    gatePath = container.appendingPathComponent(".peerlink-storage-lease-v1").path
    fence = container.appendingPathComponent(".peerlink-storage-lease-v2").path
    writers = container.appendingPathComponent(".peerlink-storage-writers-v2").path
    readers = container.appendingPathComponent(".peerlink-storage-readers-v2").path
    let gate = open(gatePath, O_CREAT | O_RDWR | Self.flags, S_IRUSR | S_IWUSR)
    guard gate >= 0 else {
      let code = errno
      if [ENOSPC, EACCES, EPERM].contains(code) {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
      }
      throw SharedStorageError.path
    }
    defer { close(gate) }
    var attrs = stat()
    guard fstat(gate, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFREG else {
      throw SharedStorageError.path
    }
    // Older binaries accept only a single-link inode. Fence that protocol
    // under its own EX lock before the first v2 lease can become visible.
    let initializing = attrs.st_nlink == 1
    let gateMode = exclusive || initializing ? LOCK_EX : LOCK_SH
    guard flock(gate, gateMode | LOCK_NB) == 0 else {
      throw SharedStorageError.busy
    }
    for fifo in [writers, readers] {
      guard mkfifo(fifo, S_IRUSR | S_IWUSR) == 0 || errno == EEXIST else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      guard lstat(fifo, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFIFO,
            attrs.st_nlink == 1 else { throw SharedStorageError.path }
    }
    for fifo in exclusive ? [writers, readers] : [writers] {
      guard try Self.isIdle(fifo) else { throw SharedStorageError.busy }
    }
    let held = open(exclusive ? writers : readers, O_RDONLY | Self.flags)
    guard held >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    // Publish only after all fallible FIFO preparation. A failed first admission
    // must leave a previous installation able to open its original lease.
    if initializing && link(gatePath, fence) != 0 && errno != EEXIST {
      let code = errno
      close(held)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    guard ownsFence(gate) else { close(held); throw SharedStorageError.busy }
    descriptor = held
  }

  private static func isIdle(_ fifo: String) throws -> Bool {
    let probe = open(fifo, O_WRONLY | flags)
    if probe >= 0 { close(probe); return false }
    guard errno == ENXIO else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    return true
  }

  private func ownsFence(_ gate: Int32) -> Bool {
    var original = stat(), alias = stat()
    return fstat(gate, &original) == 0 && original.st_nlink == 2 &&
      lstat(fence, &alias) == 0 && original.st_dev == alias.st_dev && original.st_ino == alias.st_ino
  }

  func release() {
    guard descriptor >= 0 else { return }
    close(descriptor)
    descriptor = -1
    let gate = open(gatePath, O_RDWR | Self.flags)
    guard gate >= 0 else { return }
    defer { close(gate) }
    // A concurrent admission or process death may leave the v2 fence present.
    // The next v2 owner adopts it. Never remove the original coordination inode.
    if flock(gate, LOCK_EX | LOCK_NB) == 0, ownsFence(gate),
       (try? Self.isIdle(writers)) == true, (try? Self.isIdle(readers)) == true {
      unlink(fence)
    }
  }
  deinit { release() }
}

enum SharedStoragePaths {
  /// Foundation URL.path may reintroduce /var or /tmp aliases even after
  /// resolvingSymlinksInPath. Keep the POSIX result as a String across the bridge.
  private static func posixPath(_ url: URL) throws -> String {
    guard url.isFileURL, url.path.hasPrefix("/"),
      let resolved = url.withUnsafeFileSystemRepresentation({ path in
        path.flatMap { realpath($0, nil) }
      }) else { throw SharedStorageError.path }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  static func canonicalRootPath(_ root: URL, parent: URL) throws -> String {
    var attrs = stat()
    guard lstat(root.path, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFDIR else {
      throw SharedStorageError.path
    }
    let trusted = try posixPath(parent)
    let canonical = try posixPath(root)
    guard canonical == trusted + "/peerlink" else { throw SharedStorageError.path }
    return canonical
  }

  /// Engine-owned temporary capability; preserve the POSIX spelling as String.
  static func canonicalExistingDirectoryPath(_ directory: URL) throws -> String {
    var attrs = stat()
    guard lstat(directory.path, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFDIR else {
      throw SharedStorageError.path
    }
    return try posixPath(directory)
  }

  static func root(container: URL, create: Bool, fileManager: FileManager = .default) throws -> URL {
    let trusted = container.resolvingSymlinksInPath()
    let root = trusted.appendingPathComponent("peerlink", isDirectory: true)
    let fm = fileManager
    if create && !fm.fileExists(atPath: root.path) {
      #if os(iOS)
      try fm.createDirectory(at: root, withIntermediateDirectories: false,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      #else
      try fm.createDirectory(at: root, withIntermediateDirectories: false)
      #endif
    }
    try requireRegularTreeRoot(root, parent: trusted, fileManager: fm)
    _ = try canonicalRootPath(root, parent: trusted)
    #if os(iOS)
    let attrs = try fm.attributesOfItem(atPath: root.path)
    try SharedStorageProtection.requireClassC(attrs[.protectionKey])
    #endif
    return root
  }

  static func requireRegularTreeRoot(_ root: URL, parent: URL, fileManager: FileManager = .default) throws {
    guard root.path == parent.appendingPathComponent("peerlink").path,
          root.resolvingSymlinksInPath().path == root.path,
          try fileManager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
      throw SharedStorageError.path
    }
  }

  /// Derived certificate only; Dart must independently authenticate both
  /// migration journals, group promotion and shared relocation before network.
  static func nativeReady(root: URL) -> Bool {
    for path in ["migration/shared-ready-v1", "migration/exclusive-ready-v2", "migration/canonical-database-v1"] {
      let marker = root.appendingPathComponent(path)
      guard marker.resolvingSymlinksInPath().path == marker.path,
            StorageMigrationReadiness.isReady(at: marker) else { return false }
    }
    return true
  }

  /// Foreground relocation only; ordinary NSE admission never inventories the
  /// tree. Protection is inherited by new files and independently checked here.
  static func verifyTreeProtection(root: URL) throws {
    let fm = FileManager.default
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    var failed = false
    guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: nil,
      errorHandler: { _, _ in failed = true; return false }) else { throw SharedStorageError.path }
    var count = 0
    while let entry = entries.nextObject() as? URL {
      count += 1
      // Foundation may spell the same inode as /var or /private/var. Reject
      // symlinks with lstat and check POSIX containment, not URL.path equality.
      var entryStat = stat()
      guard lstat(entry.path, &entryStat) == 0,
        [mode_t(S_IFDIR), mode_t(S_IFREG)].contains(entryStat.st_mode & mode_t(S_IFMT)),
        count <= 100_000, ProcessInfo.processInfo.systemUptime <= deadline
        else { throw SharedStorageError.path }
      let canonicalRoot = try posixPath(root)
      let canonicalEntry = try posixPath(entry)
      guard canonicalEntry.hasPrefix(canonicalRoot + "/") else {
        throw SharedStorageError.path
      }
      let attrs = try fm.attributesOfItem(atPath: entry.path)
      #if os(iOS)
      try SharedStorageProtection.requireClassC(attrs[.protectionKey])
      #endif
    }
    guard !failed else { throw SharedStorageError.path }
  }
}

/// Explicit access-group adapter. Uses the existing Flutter Keychain service
/// supplied by composition; no file export, readAll, identity generation or
/// fallback. Missing and protected-data/entitlement failures stay distinct.
struct SharedKeychainAccess {
  let service: String
  let accessGroup: String

  func read(account: String) throws -> Data? {
    var value: CFTypeRef?
    let status = SecItemCopyMatching([
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: account,
      kSecAttrAccessGroup: accessGroup,
      kSecAttrSynchronizable: false,
      kSecReturnData: true, kSecReturnAttributes: true,
      kSecMatchLimit: kSecMatchLimitOne
    ] as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    try SharedStorageFailure.requireKeychainSuccess(status)
    guard status == errSecSuccess, let item = value as? [String: Any],
          let bytes = item[kSecValueData as String] as? Data, !bytes.isEmpty,
          bytes.count <= 1_048_576,
          item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String else {
      throw SharedStorageError.keychain
    }
    return bytes
  }

  func write(account: String, data: Data) throws {
    guard !data.isEmpty, data.count <= 1_048_576 else { throw SharedStorageError.keychain }
    let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: service, kSecAttrAccount: account,
      kSecAttrAccessGroup: accessGroup, kSecAttrSynchronizable: false]
    if try read(account: account) != nil {
      try SharedStorageFailure.requireKeychainSuccess(
        SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary))
    } else {
      var added = query
      added[kSecValueData] = data
      added[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      try SharedStorageFailure.requireKeychainSuccess(SecItemAdd(added as CFDictionary, nil))
    }
    guard try read(account: account) == data else { throw SharedStorageError.keychain }
  }

  func delete(account: String) throws {
    let status = SecItemDelete([kSecClass: kSecClassGenericPassword,
      kSecAttrService: service, kSecAttrAccount: account,
      kSecAttrAccessGroup: accessGroup, kSecAttrSynchronizable: false] as CFDictionary)
    if status != errSecItemNotFound { try SharedStorageFailure.requireKeychainSuccess(status) }
  }
}

#if canImport(Flutter)
/// Explicitly constructed by an isolated composition. Merely linking this file
/// does not register a channel or activate shared/production storage. The owner
/// must retain it through Dart repository disposal and engine shutdown.
final class SharedStorageChannel {
  private let channel: FlutterMethodChannel
  private let configuration: () throws -> SharedStorageConfiguration
  private var lease: SharedStorageLease?
  private var token: String?
  private let retainLeaseUntilDispose: Bool
  private let diagnostics: NativeDiagnosticBuffer?

  init(messenger: FlutterBinaryMessenger,
       configuration: @escaping () throws -> SharedStorageConfiguration = { try .fromBundle() },
       retainLeaseUntilDispose: Bool = false,
       diagnostics: NativeDiagnosticBuffer? = nil) {
    self.configuration = configuration
    self.retainLeaseUntilDispose = retainLeaseUntilDispose
    self.diagnostics = diagnostics
    channel = FlutterMethodChannel(name: "org.simplegear.peerlink/shared_storage", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "shared_storage_unavailable", message: nil, details: nil)); return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    var stage = SharedStorageFailureStage.configuration
    do {
      guard let args = call.arguments as? [String: Any], let requestToken = args["token"] as? String,
        requestToken.range(of: #"\A[0-9a-f]{32}\z"#, options: .regularExpression) != nil else { throw SharedStorageError.configuration }
      if call.method == "release" {
        stage = .release
        if token == requestToken {
          if !retainLeaseUntilDispose { lease?.release(); lease = nil }
          token = nil
        }
        result(true); return
      }
      let config = try configuration()
      if call.method == "acquire" {
        let policy = try SharedStorageAcquirePolicy(requireReady: args["requireReady"] as? Bool == true,
          existingExclusive: args["existingExclusive"])
        if retainLeaseUntilDispose {
          #if PEERLINK_NSE_PRODUCTION_CATCHUP
          try policy.requireRetainedAdmission(allowShared: true)
          #else
          try policy.requireRetainedAdmission(allowShared: false)
          #endif
        }
        stage = .lease
        guard lease == nil else { throw SharedStorageError.busy }
        stage = .container
        let container = try config.discoverContainer()
        stage = .lease
        let acquired = try SharedStorageLease(container: container, exclusive: policy.exclusive)
        do {
          stage = .root
          let root = try SharedStoragePaths.root(container: container, create: policy.createRoot)
          stage = .readiness
          let ready = SharedStoragePaths.nativeReady(root: root)
          guard !policy.requireReady || ready else { throw SharedStorageError.missing }
          stage = .root
          let canonical = try SharedStoragePaths.canonicalRootPath(root, parent: container)
          lease = acquired; token = requestToken
          result(["root": canonical,
            "ready": ready, "protection": SharedStorageProtection.verification]); return
        } catch { acquired.release(); throw error }
      }
      if call.method == "treeProtection" {
        stage = .lease
        guard lease != nil, token == requestToken else { throw SharedStorageError.busy }
        stage = .protection
        let root = try SharedStoragePaths.root(container: config.discoverContainer(), create: false)
        try SharedStoragePaths.verifyTreeProtection(root: root)
        #if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP
        if retainLeaseUntilDispose, let lease = lease {
          diagnostics?.enableProtectedExport(root: root, retaining: lease)
        }
        #endif
        result(true); return
      }
      guard !retainLeaseUntilDispose || call.method == "read" else { throw SharedStorageError.configuration }
      #if PEERLINK_SHARED_STORAGE_FOUNDATION
      if call.method.hasPrefix("fixture") {
        guard lease != nil, token == requestToken,
          config.appGroup == "group.org.simplegear.peerlinkapp.shared-fixture",
          config.keychainGroup.hasSuffix(".org.simplegear.peerlinkapp.shared-fixture") else {
          throw SharedStorageError.configuration
        }
        if call.method == "fixtureRoot" {
          let container = try config.discoverContainer()
          let source = container.appendingPathComponent("fixture-private", isDirectory: true)
          if !FileManager.default.fileExists(atPath: source.path) {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false,
              attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
          }
          guard source.resolvingSymlinksInPath().path == source.path else { throw SharedStorageError.path }
          result(source.path); return
        }
        guard let key = args["key"] as? String, key.hasPrefix("peerlink."),
          key.utf8.count <= 2048, !key.contains("group_key") else { throw SharedStorageError.configuration }
        guard let bundleID = Bundle.main.bundleIdentifier else { throw SharedStorageError.configuration }
        let privateFixture = SharedKeychainAccess(service: "org.simplegear.peerlink.shared-fixture.private",
          accessGroup: String(config.keychainGroup.prefix(10)) + "." + bundleID)
        switch call.method {
        case "fixtureRead":
          if let data = try privateFixture.read(account: key) {
            guard let value = String(data: data, encoding: .utf8) else { throw SharedStorageError.keychain }
            result(value)
          } else { result(nil) }
        case "fixtureWrite":
          guard let value = args["value"] as? String else { throw SharedStorageError.keychain }
          try privateFixture.write(account: key, data: Data(value.utf8)); result(true)
        case "fixtureDelete": try privateFixture.delete(account: key); result(true)
        default: result(FlutterMethodNotImplemented)
        }
        return
      }
      #endif
      guard lease != nil, token == requestToken, let key = args["key"] as? String,
        key.hasPrefix("peerlink."), key.utf8.count <= 2048, !key.contains("group_key") else {
        throw SharedStorageError.configuration
      }
      stage = .keychain
      let secrets = SharedKeychainAccess(service: "flutter_secure_storage_service", accessGroup: config.keychainGroup)
      switch call.method {
      case "read":
        if let data = try secrets.read(account: key) {
          guard let value = String(data: data, encoding: .utf8) else { throw SharedStorageError.keychain }
          result(value)
        } else { result(nil) }
      case "write":
        guard let value = args["value"] as? String else { throw SharedStorageError.keychain }
        try secrets.write(account: key, data: Data(value.utf8)); result(true)
      case "delete": try secrets.delete(account: key); result(true)
      default: result(FlutterMethodNotImplemented)
      }
    } catch {
      result(FlutterError(code: "shared_storage_unavailable", message: nil,
        details: SharedStorageFailure.details(error, stage: stage)))
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    // A production diagnostic append may retain this same RAII lease briefly.
    if !retainLeaseUntilDispose { lease?.release() }
  }
}
#endif
