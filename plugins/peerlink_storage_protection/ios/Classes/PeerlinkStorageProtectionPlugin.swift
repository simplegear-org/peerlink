// SPDX-License-Identifier: MPL-2.0
import Flutter
import Foundation
#if PEERLINK_SIMULATOR_STORAGE_TEST
#if !DEBUG || !targetEnvironment(simulator)
#error("Simulator storage testing requires a Debug Simulator build")
#endif
#endif

/// Per-engine filesystem adapter. Foundation only: also suitable for an
/// extension adapter once App Group/key access has its own acceptance gate.
public final class PeerlinkStorageProtectionPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "org.simplegear.peerlink/storage_protection", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(PeerlinkStorageProtectionPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "prepare" else { result(FlutterMethodNotImplemented); return }
    guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
      result(FlutterError(code: "storage_unavailable", message: "Invalid storage request", details: nil)); return
    }
    // Attribute traversal must not block the Flutter/platform event loop.
    DispatchQueue.global(qos: .utility).async {
      do {
        try Self.prepare(path: path, create: args["create"] as? Bool == true,
                         requireExisting: args["requireExisting"] as? Bool == true,
                         temporary: args["temporary"] as? Bool == true,
                         verifyOnly: args["verifyOnly"] as? Bool == true)
        DispatchQueue.main.async { result(true) }
      } catch {
        let code = Self.failureCode(error)
        DispatchQueue.main.async {
          result(FlutterError(code: code, message: "Protected storage is unavailable", details: nil))
        }
      }
    }
  }

  private static func prepare(path: String, create: Bool, requireExisting: Bool, temporary: Bool, verifyOnly: Bool) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    let fm = FileManager.default
    let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create)
    let temporaryLeaf = URL(fileURLWithPath: path).lastPathComponent == "peerlink-log-export-v1"
      ? "peerlink-log-export-v1" : "peerlink-media-v1"
    let expected = temporary
      ? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(temporaryLeaf, isDirectory: true)
      : support.appendingPathComponent("peerlink", isDirectory: true)
    let root = try StorageProtectionPath.validate(path, expected: expected, allowMissing: true)
    // Explicit parent protection covers subsequently created canonical roots,
    // migration stages, DB sidecars and object shards through inheritance.
    // This needs no default-data-protection provisioning entitlement.
    try protect(support, fm: fm, repair: !verifyOnly)

    // Do not use UIApplication.isProtectedDataAvailable: it can be false on an
    // ordinary screen lock even though class C is available after first unlock.
    // A class-C write/read probe gates ALL subsequent Dart migration/key work.
    let probe = support.appendingPathComponent(".peerlink-protection-access-v1")
    let bytes = Data("access".utf8)
    if !fm.fileExists(atPath: probe.path) {
      try bytes.write(to: probe, options: .completeFileProtectionUntilFirstUserAuthentication)
    }
    guard probe.resolvingSymlinksInPath().path == support.resolvingSymlinksInPath().appendingPathComponent(probe.lastPathComponent).path else {
      throw ProtectionError.invalidRoot
    }
    try protect(probe, fm: fm)
    guard try Data(contentsOf: probe) == bytes else { throw ProtectionError.unavailable }

    if create && !verifyOnly {
      try fm.createDirectory(at: root, withIntermediateDirectories: true,
                             attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }
    guard fm.fileExists(atPath: root.path) else {
      if requireExisting { throw StorageProtectionPathError.missing }
      return
    }
    // Creation is followed by lstat + POSIX realpath before protection/traversal.
    // A symlink at the leaf is rejected even if it resolves inside the parent.
    _ = try StorageProtectionPath.validate(root.path, expected: expected, allowMissing: false)
    try protect(root, fm: fm, repair: !verifyOnly)
    var traversalFailed = false
    guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                     options: [], errorHandler: { _, _ in traversalFailed = true; return false }) else {
      throw ProtectionError.unavailable
    }
    var count = 0
    while let entry = entries.nextObject() as? URL {
      count += 1
      guard count <= 100_000, ProcessInfo.processInfo.systemUptime <= deadline else { throw ProtectionError.limit }
      try protect(entry, fm: fm, repair: !verifyOnly)
    }
    if traversalFailed { throw ProtectionError.unavailable }
  }

  private static func protect(_ url: URL, fm: FileManager, repair: Bool = true) throws {
    let attrs = try fm.attributesOfItem(atPath: url.path)
    guard let type = attrs[.type] as? FileAttributeType,
          type == .typeDirectory || type == .typeRegular else { throw ProtectionError.invalidRoot }
    if repair && attrs[.protectionKey] as? FileProtectionType != .completeUntilFirstUserAuthentication {
      try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
    }
    let checked = try fm.attributesOfItem(atPath: url.path)
    #if PEERLINK_SIMULATOR_STORAGE_TEST
    guard Bundle.main.object(forInfoDictionaryKey: "PeerLinkSimulatorStorageTest") as? String == "YES",
      Bundle.main.object(forInfoDictionaryKey: "PeerLinkSimulatorStorageConfiguration") as? String == "Debug",
      _isDebugAssertConfiguration() else { throw ProtectionError.unavailable }
    if checked[.protectionKey] == nil { return }
    #endif
    let raw = (checked[.protectionKey] as? FileProtectionType)?.rawValue ?? checked[.protectionKey] as? String
    guard raw == FileProtectionType.completeUntilFirstUserAuthentication.rawValue else {
      throw ProtectionError.classMismatch
    }
  }

  private static func failureCode(_ error: Error) -> String {
    switch error {
    case StorageProtectionPathError.invalidRoot, ProtectionError.invalidRoot:
      return "storage_protection_invalid_root"
    case StorageProtectionPathError.missing:
      return "storage_protection_root_missing"
    case ProtectionError.limit:
      return "storage_protection_limit"
    case ProtectionError.classMismatch:
      return "storage_protection_class_mismatch"
    default:
      let value = error as NSError
      if (value.domain == NSPOSIXErrorDomain && value.code == 28) ||
          (value.domain == NSCocoaErrorDomain && value.code == NSFileWriteOutOfSpaceError) {
        return "storage_protection_full"
      }
      if (value.domain == NSPOSIXErrorDomain && [1, 13].contains(value.code)) ||
          (value.domain == NSCocoaErrorDomain &&
           [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(value.code)) {
        return "storage_protection_permission_denied"
      }
      return "storage_unavailable"
    }
  }

  private enum ProtectionError: Error { case invalidRoot, unavailable, limit, classMismatch }
}
