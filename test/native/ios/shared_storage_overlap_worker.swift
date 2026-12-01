// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin
import Security

// Test-only process entrypoint. Uses the production lease/readiness owners;
// Keychain mode uses only fixed synthetic items; never opens user data,
// a Flutter runtime or a network connection.
@main struct SharedStorageOverlapWorker {
  // Load the exact bundled SQLCipher, never the platform plaintext SQLite.
  // This fixture has only a fixed synthetic row/key and no production data.
  static func database(_ root: URL, create: Bool) -> (() -> Void)? {
    guard let library = ProcessInfo.processInfo.environment["PEERLINK_OVERLAP_SQLCIPHER"] else { return nil }
    guard let handle = dlopen(library, RTLD_NOW | RTLD_LOCAL) else { exit(70) }
    func symbol<T>(_ name: String, _ type: T.Type) -> T {
      guard let pointer = dlsym(handle, name) else { exit(71) }
      return unsafeBitCast(pointer, to: type)
    }
    let openDB = symbol("sqlite3_open_v2", (@convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>?, Int32, UnsafePointer<CChar>?) -> Int32).self)
    let closeDB = symbol("sqlite3_close", (@convention(c) (OpaquePointer?) -> Int32).self)
    let exec = symbol("sqlite3_exec", (@convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32).self)
    let prepare = symbol("sqlite3_prepare_v2", (@convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32).self)
    let step = symbol("sqlite3_step", (@convention(c) (OpaquePointer?) -> Int32).self)
    let text = symbol("sqlite3_column_text", (@convention(c) (OpaquePointer?, Int32) -> UnsafePointer<UInt8>?).self)
    let finalize = symbol("sqlite3_finalize", (@convention(c) (OpaquePointer?) -> Int32).self)
    var connection: OpaquePointer?
    guard openDB(root.appendingPathComponent("synthetic.sqlite").path, &connection,
                 create ? 6 : 1, nil) == 0 else { exit(72) }
    func execute(_ sql: String) {
      guard exec(connection, sql, nil, nil, nil) == 0 else { exit(73) }
    }
    func query(_ sql: String) -> String {
      var statement: OpaquePointer?
      guard prepare(connection, sql, -1, &statement, nil) == 0 else { exit(74) }
      defer { _ = finalize(statement) }
      guard step(statement) == 100, let value = text(statement, 0) else { exit(75) }
      return String(cString: value)
    }
    execute("PRAGMA key='synthetic-acceptance-only'")
    guard !query("PRAGMA cipher_version").isEmpty else { exit(76) }
    if create {
      execute("CREATE TABLE fixture(value TEXT NOT NULL)")
      execute("INSERT INTO fixture VALUES('synthetic-row')")
    }
    guard query("PRAGMA integrity_check") == "ok",
          query("SELECT value FROM fixture") == "synthetic-row" else { exit(77) }
    return { _ = closeDB(connection); dlclose(handle) }
  }

  static func main() throws {
    let args = CommandLine.arguments
    guard args.count == 3 else { exit(64) }
    let mode = args[1]
    let container = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
    if mode.hasPrefix("keychain-") {
      let access = SharedKeychainAccess(service: "peerlink.release.gate.synthetic",
        accessGroup: "36WZ459LJ7.org.simplegear.peerlinkapp")
      let bytes = Data("synthetic-acceptance-only".utf8)
      if mode == "keychain-write" {
        try access.write(account: "synthetic", data: bytes)
      } else if mode == "keychain-default" {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([
          kSecClass: kSecClassGenericPassword,
          kSecAttrService: "peerlink.release.gate.synthetic",
          kSecAttrAccount: "synthetic", kSecReturnData: true
        ] as CFDictionary, &item)
        try SharedStorageFailure.requireKeychainSuccess(status)
        guard item as? Data == bytes else { exit(65) }
      } else if mode == "keychain-read" {
        guard try access.read(account: "synthetic") == bytes,
          try access.read(account: "missing") == nil else { exit(65) }
      } else if mode == "keychain-denied" {
        do {
          _ = try access.read(account: "synthetic")
          exit(66)
        } catch {
          let reason = SharedStorageFailure.details(error, stage: .keychain)["reason_code"]
          guard reason == "keychain_entitlement_missing" || reason == "keychain_access_denied" else { exit(67) }
        }
      } else { exit(64) }
      print("KEYCHAIN_PASS"); return
    }
    do {
      let existing = ["reader", "catchup", "admission"].contains(mode)
      let policy = try SharedStorageAcquirePolicy(requireReady: existing,
        existingExclusive: mode == "admission" ? true : nil)
      if mode == "catchup" { try policy.requireRetainedAdmission(allowShared: true) }
      if mode == "admission" { try policy.requireRetainedAdmission(allowShared: false) }
      let lease = try SharedStorageLease(container: container, exclusive: policy.exclusive)
      defer { lease.release() }
      let root = try SharedStoragePaths.root(container: container, create: mode == "prepare")
      if existing && !SharedStoragePaths.nativeReady(root: root) {
        print("DEFERRED"); return
      }
      let closeDatabase = ["prepare", "reader", "catchup"].contains(mode)
        ? database(root, create: mode == "prepare") : nil
      defer { closeDatabase?() }
      if mode == "publish" {
        let directory = root.appendingPathComponent("migration")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for name in ["shared-ready-v1", "exclusive-ready-v2", "canonical-database-v1"] {
          try Data("complete".utf8).write(to: directory.appendingPathComponent(name))
        }
        print("PUBLISHED"); return
      }
      if mode == "prepare" { print("PREPARED"); return }
      print("HELD:\(getpid())")
      fflush(stdout)
      // A test driver owns this bounded hold and may SIGKILL only this PID.
      sleep(20)
    } catch SharedStorageError.busy {
      print("BUSY")
    }
  }
}
