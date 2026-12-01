// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin

/// Instance-scoped native FileManager seam, absent from application targets.
private final class FaultManager: FileManager, @unchecked Sendable {
  var creationError: Int?
  var partial = false
  var protectionError = false
  var unavailable = false
  var hits = 0
  override func containerURL(forSecurityApplicationGroupIdentifier group: String) -> URL? {
    if unavailable { hits += 1; return nil }
    return super.containerURL(forSecurityApplicationGroupIdentifier: group)
  }
  override func createDirectory(at url: URL, withIntermediateDirectories intermediate: Bool,
                                attributes: [FileAttributeKey: Any]? = nil) throws {
    if let code = creationError {
      hits += 1
      if partial { try super.createDirectory(at: url, withIntermediateDirectories: intermediate, attributes: attributes) }
      throw NSError(domain: NSPOSIXErrorDomain, code: code,
                    userInfo: [NSLocalizedDescriptionKey: "secret/path/key-canary"])
    }
    try super.createDirectory(at: url, withIntermediateDirectories: intermediate, attributes: attributes)
  }
  override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
    if protectionError && path.hasSuffix("/peerlink") {
      hits += 1
      throw SharedStorageError.protectionMismatch
    }
    return try super.attributesOfItem(atPath: path)
  }
}

@main struct SharedStorageRootFaultTests {
  static func main() throws {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("peerlink-root-fault-\(UUID().uuidString)")
    try fm.createDirectory(at: sandbox, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: sandbox) }
    let config = try SharedStorageConfiguration(values: [
      "appGroup": "group.org.simplegear.peerlinkapp", "keychainGroup": "36WZ459LJ7.org.simplegear.peerlinkapp"])
    let absent = FaultManager()
    absent.unavailable = true
    do { _ = try config.discoverContainer(fileManager: absent); fatalError("Expected unavailable App Group") }
    catch { assert(SharedStorageFailure.details(error, stage: .container)["reason_code"] == "app_group_unavailable") }
    assert(absent.hits == 1)

    for (index, scenario) in ["create", "permission", "enospc", "file", "symlink", "partial", "protection", "os_permission"].enumerated() {
      let container = sandbox.appendingPathComponent("case-\(index)")
      try fm.createDirectory(at: container, withIntermediateDirectories: false)
      // Source sentinel is outside the candidate root; no identity/key API is
      // reachable from this Foundation-only worker.
      let source = container.appendingPathComponent("source")
      try Data("preserved".utf8).write(to: source)
      let root = container.appendingPathComponent("peerlink")
      let adapter = FaultManager()
      var reason = "invalid_canonical_root"
      switch scenario {
      case "create": adapter.creationError = Int(EIO); reason = "storage_unavailable"
      case "permission": adapter.creationError = Int(EACCES); reason = "permission_denied"
      case "enospc": adapter.creationError = Int(ENOSPC); reason = "storage_full"
      case "file": try Data("not a directory".utf8).write(to: root)
      case "symlink": try fm.createSymbolicLink(at: root, withDestinationURL: container)
      case "partial": adapter.creationError = Int(EIO); adapter.partial = true; reason = "storage_unavailable"
      case "protection": adapter.protectionError = true; reason = "protection_class_mismatch"
      case "os_permission": assert(chmod(container.path, 0o500) == 0); reason = "permission_denied"
      default: fatalError("Unknown scenario")
      }
      if scenario == "os_permission" {
        do { _ = try SharedStorageLease(container: container); fatalError("Expected lease creation permission denial") }
        catch { assert(SharedStorageFailure.details(error, stage: .lease)["reason_code"] == "permission_denied") }
      }
      do {
        _ = try SharedStoragePaths.root(container: container, create: true, fileManager: adapter)
        fatalError("Expected root denial: \(scenario)")
      } catch {
        let details = SharedStorageFailure.details(error, stage: .root)
        assert(details["reason_code"] == reason, "Wrong reason for \(scenario): \(details)")
        assert(!String(describing: details).contains("canary"))
      }
      assert(!SharedStoragePaths.nativeReady(root: root))
      let preserved = try Data(contentsOf: source)
      assert(preserved == Data("preserved".utf8))
      if scenario == "file" || scenario == "symlink" { try fm.removeItem(at: root) }
      if scenario == "os_permission" { assert(chmod(container.path, 0o700) == 0) }
      adapter.creationError = nil; adapter.protectionError = false
      // Retry must use the same candidate directory, never a private fallback.
      let retry = try SharedStoragePaths.root(container: container, create: true, fileManager: adapter)
      assert(retry.path == root.path)
      _ = try SharedStoragePaths.root(container: container, create: true, fileManager: adapter)
      assert(!SharedStoragePaths.nativeReady(root: root))
      print("ROOT_FAULT \(scenario) PASS")
    }
    print("ROOT_CREATION_FAULTS PASS (native API injection; OS EACCES; no OS ENOSPC)")
  }
}
