// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin
import Security

private struct PoisonProtection: CustomStringConvertible {
  var description: String { fatalError("Never stringify protected attributes") }
}

@main struct SharedStorageFoundationTests {
  static func denied(_ action: () throws -> Void) {
    do { try action(); fatalError("Expected denial") } catch { }
  }

  static func treePathContract(base: String) throws {
    let fm = FileManager.default
    let container = URL(fileURLWithPath: base, isDirectory: true)
      .appendingPathComponent("shared-tree-\(UUID().uuidString)")
    try fm.createDirectory(at: container, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: container) }
    let root = try SharedStoragePaths.root(container: container, create: true)
    let canonical = try SharedStoragePaths.canonicalRootPath(root, parent: container)
    // Derive aliases from POSIX, never Foundation URL.path: Foundation can
    // already have shortened /private/var to /var, skipping a conditional test.
    assert(canonical.hasPrefix("/private/"))
    let alias = String(canonical.dropFirst("/private".count))
    assert(alias != canonical)
    let roots = [canonical, alias].map { URL(fileURLWithPath: $0, isDirectory: true) }
    let nested = root.appendingPathComponent("nested/deeper", isDirectory: true)
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    let file = nested.appendingPathComponent("file")
    let sentinel = Data("synthetic-preserved".utf8)
    try sentinel.write(to: file)
    for spelling in roots { try SharedStoragePaths.verifyTreeProtection(root: spelling) }

    let unsafe = nested.appendingPathComponent("unsafe")
    for target in [nested, container, container.appendingPathComponent("missing")] {
      try fm.createSymbolicLink(at: unsafe, withDestinationURL: target)
      for spelling in roots {
        do {
          try SharedStoragePaths.verifyTreeProtection(root: spelling)
          fatalError("Expected tree symlink denial")
        } catch {
          assert(SharedStorageFailure.details(error, stage: .protection) ==
            ["stage": "protection", "reason_code": "invalid_canonical_root"])
        }
      }
      try fm.removeItem(at: unsafe)
    }
    assert(mkfifo(unsafe.path, S_IRUSR | S_IWUSR) == 0)
    for spelling in roots { denied { try SharedStoragePaths.verifyTreeProtection(root: spelling) } }
    try fm.removeItem(at: unsafe)
    for spelling in roots { try SharedStoragePaths.verifyTreeProtection(root: spelling) }
    let preserved = try Data(contentsOf: file)
    assert(preserved == sentinel)
    print("Shared tree POSIX aliases/nested tree/symlink/FIFO: PASS")
  }

  static func engineTemporaryPathContract() throws {
    // Foundation may respell POSIX /private/tmp as /tmp on Apple platforms.
    // Preserve the String across the engine boundary instead of wrapping in URL.
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent("peerlink-nse-\(UUID().uuidString)")
    try fm.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: temp) }
    let canonicalTemp = try SharedStoragePaths.canonicalExistingDirectoryPath(temp)
    let raw = realpath(temp.path, nil)!
    assert(canonicalTemp == String(cString: raw))
    free(raw)
    let alias = temp.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: temp)
    denied { _ = try SharedStoragePaths.canonicalExistingDirectoryPath(alias) }
    denied { _ = try SharedStoragePaths.canonicalExistingDirectoryPath(temp.appendingPathComponent("missing")) }
    let file = temp.appendingPathComponent("file")
    try Data([1]).write(to: file)
    denied { _ = try SharedStoragePaths.canonicalExistingDirectoryPath(file) }
    let preserved = try Data(contentsOf: file)
    assert(preserved == Data([1]))
    print("Engine temp POSIX String/non-link existing directory: PASS")
  }

  static func main() throws {
    try engineTemporaryPathContract()
    let prepare = try SharedStorageAcquirePolicy(requireReady: false, existingExclusive: nil)
    assert(prepare.exclusive && prepare.createRoot && !prepare.requireReady)
    let shared = try SharedStorageAcquirePolicy(requireReady: true, existingExclusive: nil)
    assert(!shared.exclusive && !shared.createRoot && shared.requireReady)
    let existing = try SharedStorageAcquirePolicy(requireReady: true, existingExclusive: true)
    assert(existing.exclusive && !existing.createRoot && existing.requireReady)
    try shared.requireRetainedAdmission(allowShared: true)
    try existing.requireRetainedAdmission(allowShared: false)
    denied { try shared.requireRetainedAdmission(allowShared: false) }
    denied { try prepare.requireRetainedAdmission(allowShared: true) }
    denied { _ = try SharedStorageAcquirePolicy(requireReady: false, existingExclusive: true) }
    denied { _ = try SharedStorageAcquirePolicy(requireReady: true, existingExclusive: "private-canary") }
    try SharedStorageProtection.requireClassC(FileProtectionType.completeUntilFirstUserAuthentication)
    try SharedStorageProtection.requireClassC(FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
    for value: Any? in [nil, FileProtectionType.none, FileProtectionType.complete,
        "private-path/key-canary", 17, PoisonProtection()] {
      denied { try SharedStorageProtection.requireClassC(value) }
    }
    assert(SharedStorageFailure.details(SharedStorageError.protectionMissing, stage: .root) ==
      ["stage": "protection", "reason_code": "protection_attribute_missing"])
    for (failure, reason) in [(SharedStorageError.entitlement, "app_group_unavailable"),
        (.busy, "lease_unavailable"), (.keychain, "keychain_unavailable"),
        (.keychainEntitlement, "keychain_entitlement_missing"), (.keychainDenied, "keychain_access_denied"),
        (.protectionMismatch, "protection_class_mismatch"), (.protectionInvalid, "protection_attribute_invalid")] {
      assert(SharedStorageFailure.details(failure, stage: .keychain)["reason_code"] == reason)
    }
    let unsafe = NSError(domain: "private-path/key-canary", code: 28,
      userInfo: [NSLocalizedDescriptionKey: "secret/path/account"])
    assert(SharedStorageFailure.details(unsafe, stage: .root) ==
      ["stage": "root", "reason_code": "storage_unavailable"])
    assert(SharedStorageFailure.details(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), stage: .root)["reason_code"] == "storage_full")
    for code in [Int(EACCES), Int(EPERM)] {
      assert(SharedStorageFailure.details(NSError(domain: NSPOSIXErrorDomain, code: code), stage: .root)["reason_code"] == "permission_denied")
      assert(SharedStorageFailure.details(NSError(domain: "untrusted", code: code), stage: .root)["reason_code"] == "storage_unavailable")
    }
    for code in [NSFileReadNoPermissionError, NSFileWriteNoPermissionError] {
      assert(SharedStorageFailure.details(NSError(domain: NSCocoaErrorDomain, code: code), stage: .root)["reason_code"] == "permission_denied")
    }
    for (domain, code) in [(NSPOSIXErrorDomain, Int(ENOENT)),
        (NSCocoaErrorDomain, NSFileNoSuchFileError),
        (NSCocoaErrorDomain, NSFileReadNoSuchFileError)] {
      let failure = NSError(domain: domain, code: code,
        userInfo: [NSLocalizedDescriptionKey: "secret/path/account"])
      assert(SharedStorageFailure.details(failure, stage: .root) ==
        ["stage": "root", "reason_code": "root_missing"])
      assert(SharedStorageFailure.details(failure, stage: .keychain)["reason_code"] == "storage_unavailable")
      assert(SharedStorageFailure.details(NSError(domain: "untrusted", code: code), stage: .root)["reason_code"] == "storage_unavailable")
    }
    let absentRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      _ = try SharedStoragePaths.root(container: absentRoot, create: false)
      assertionFailure("Missing existing root was admitted")
    } catch {
      assert(SharedStorageFailure.details(error, stage: .root)["reason_code"] == "root_missing")
      assert(!FileManager.default.fileExists(atPath: absentRoot.path))
    }
    denied { try SharedStorageFailure.requireKeychainSuccess(errSecMissingEntitlement) }
    denied { try SharedStorageFailure.requireKeychainSuccess(errSecInteractionNotAllowed) }
    try SharedStorageFailure.requireKeychainSuccess(errSecSuccess)
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "hold" {
      let container = URL(fileURLWithPath: CommandLine.arguments[2])
      let lease = try SharedStorageLease(container: container)
      try Data("held".utf8).write(to: container.appendingPathComponent("child-held"))
      _ = withExtendedLifetime(lease) { sleep(30) }
      return
    }
    let fm = FileManager.default
    let container = fm.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("shared-foundation-\(UUID().uuidString)")
    try fm.createDirectory(at: container, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: container) }
    denied { _ = try SharedStorageConfiguration(values: [:]) }
    for name in ["group...", "group.x/../../escape", "sandbox", "group.org.example\n"] {
      denied { _ = try SharedStorageConfiguration(values: ["appGroup": name, "keychainGroup": "ABCDEFGHIJ.org.example.shared"]) }
    }
    let configuration = try SharedStorageConfiguration(values: [
      "appGroup": "group.org.example.synthetic", "keychainGroup": "ABCDEFGHIJ.org.example.shared"])
    assert(configuration.appGroup == "group.org.example.synthetic")
    // No build configuration means no native production admission.
    denied { _ = try SharedStorageConfiguration.fromBundle() }
    let root = try SharedStoragePaths.root(container: container, create: true)
    let canonical = try SharedStoragePaths.canonicalRootPath(root, parent: container)
    let resolved = realpath(root.path, nil)!
    assert(canonical == String(cString: resolved))
    free(resolved)
    assert(canonical.hasPrefix("/"))
    denied { _ = try SharedStoragePaths.canonicalRootPath(root, parent: container.deletingLastPathComponent()) }
    let internalTarget = root.appendingPathComponent("internal")
    try fm.createDirectory(at: internalTarget, withIntermediateDirectories: false)
    let internalLink = root.appendingPathComponent("link")
    try fm.createSymbolicLink(at: internalLink, withDestinationURL: internalTarget)
    denied { try SharedStoragePaths.verifyTreeProtection(root: root) }
    try fm.removeItem(at: internalLink)
    try fm.removeItem(at: internalTarget)
    _ = try SharedStoragePaths.root(container: container, create: true)
    try SharedStoragePaths.verifyTreeProtection(root: root)
    try treePathContract(base: "/tmp")
    try treePathContract(base: fm.temporaryDirectory.path)
    assert(!SharedStoragePaths.nativeReady(root: root))
    let migration = root.appendingPathComponent("migration")
    try fm.createDirectory(at: migration, withIntermediateDirectories: false)
    for name in ["shared-ready-v1", "exclusive-ready-v2", "canonical-database-v1"] {
      try Data("complete".utf8).write(to: migration.appendingPathComponent(name))
    }
    assert(SharedStoragePaths.nativeReady(root: root))
    let ready = migration.appendingPathComponent("shared-ready-v1")
    try Data("copying!".utf8).write(to: ready)
    assert(!SharedStoragePaths.nativeReady(root: root))
    try fm.removeItem(at: ready)
    try fm.createSymbolicLink(at: ready, withDestinationURL: migration.appendingPathComponent("exclusive-ready-v2"))
    assert(!SharedStoragePaths.nativeReady(root: root))
    let oldPath = container.appendingPathComponent(".peerlink-storage-lease-v1").path
    let old = open(oldPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
    assert(old >= 0 && flock(old, LOCK_SH | LOCK_NB) == 0)
    denied { _ = try SharedStorageLease(container: container, exclusive: false) }
    assert(flock(old, LOCK_UN) == 0)
    defer { close(old) }
    let lease = try SharedStorageLease(container: container)
    var attrs = stat()
    assert(fstat(old, &attrs) == 0 && attrs.st_nlink == 2) // v1 refuses admission
    assert(flock(old, LOCK_EX | LOCK_NB) == 0) // no lifetime advisory lock
    assert(flock(old, LOCK_UN) == 0)
    denied { _ = try SharedStorageLease(container: container) }
    lease.release()
    assert(fstat(old, &attrs) == 0 && attrs.st_nlink == 1)
    let runner = try SharedStorageLease(container: container, exclusive: false)
    let extensionReader = try SharedStorageLease(container: container, exclusive: false)
    denied { _ = try SharedStorageLease(container: container) }
    runner.release()
    denied { _ = try SharedStorageLease(container: container) }
    extensionReader.release()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["hold", container.path]
    try child.run()
    let until = Date().addingTimeInterval(10)
    while !fm.fileExists(atPath: container.appendingPathComponent("child-held").path), Date() < until {
      usleep(1000)
    }
    assert(fm.fileExists(atPath: container.appendingPathComponent("child-held").path))
    assert(kill(child.processIdentifier, SIGSTOP) == 0)
    var stopped: Int32 = 0
    assert(waitpid(child.processIdentifier, &stopped, WUNTRACED) == child.processIdentifier)
    assert(flock(old, LOCK_EX | LOCK_NB) == 0)
    assert(flock(old, LOCK_UN) == 0)
    denied { _ = try SharedStorageLease(container: container) }
    kill(child.processIdentifier, SIGKILL)
    child.waitUntilExit()
    assert(child.terminationReason == .uncaughtSignal)
    let recovered = try SharedStorageLease(container: container)
    recovered.release()
    // Root and intermediate directory links must never pass readiness.
    try fm.removeItem(at: root)
    try fm.createSymbolicLink(at: root, withDestinationURL: container)
    denied { _ = try SharedStoragePaths.root(container: container, create: false) }
    denied { _ = try SharedStoragePaths.canonicalRootPath(root, parent: container) }
    print("Shared config/path/native gate/lease/independent-process SIGKILL: PASS")
  }
}
