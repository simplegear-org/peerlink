// SPDX-License-Identifier: MPL-2.0
import Foundation

@main struct StorageMigrationReadinessTests {
  static func main() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("migration-gate-\(UUID().uuidString)")
    let marker = root.appendingPathComponent("exclusive-ready-v2")
    assert(!StorageMigrationReadiness.isReady(at: marker))
    assert(!FileManager.default.fileExists(atPath: root.path))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for value in ["", "staging", "complete\n", "invalid!"] {
      try Data(value.utf8).write(to: marker, options: .atomic)
      assert(!StorageMigrationReadiness.isReady(at: marker))
    }
    try Data("complete".utf8).write(to: marker, options: .atomic)
    assert(StorageMigrationReadiness.isReady(at: marker))
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: marker)
    assert(!StorageMigrationReadiness.isReady(at: alias))
    try FileManager.default.removeItem(at: marker)
    assert(!StorageMigrationReadiness.isReady(at: marker))
    print("Storage migration native admission: PASS")
  }
}
