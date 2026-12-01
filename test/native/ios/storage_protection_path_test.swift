// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin

@main struct StorageProtectionPathTests {
  static func main() throws {
    let fm = FileManager.default
    var assertions = 0
    func refused(_ path: String, expected: URL) throws {
      do {
        _ = try StorageProtectionPath.validate(path, expected: expected, allowMissing: true)
        fatalError("Unsafe path admitted")
      } catch StorageProtectionPathError.invalidRoot { assertions += 1 }
    }
    for base in [URL(fileURLWithPath: "/tmp"), fm.temporaryDirectory] {
      let parent = base.appendingPathComponent("peerlink-protection-\(UUID().uuidString)")
      try fm.createDirectory(at: parent, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: parent) }
      let expected = parent.appendingPathComponent("peerlink-media-v1", isDirectory: true)
      let sentinel = parent.appendingPathComponent("source-sentinel")
      let bytes = Data("source remains unchanged".utf8)
      try bytes.write(to: sentinel)
      // First launch: no root. Validation must not create it or require its
      // realpath. Both the OS spelling and the POSIX spelling are legitimate.
      let canonicalParent = parent.path.withCString { realpath($0, nil)! }
      let canonical = String(cString: canonicalParent) + "/peerlink-media-v1"
      free(canonicalParent)
      for path in [expected.path, canonical] {
        _ = try StorageProtectionPath.validate(path, expected: expected, allowMissing: true)
        assert(!fm.fileExists(atPath: expected.path)); assertions += 1
        do {
          _ = try StorageProtectionPath.validate(path, expected: expected, allowMissing: false)
          fatalError("Missing root admitted as existing")
        } catch StorageProtectionPathError.missing { assertions += 1 }
      }
      try fm.createDirectory(at: expected, withIntermediateDirectories: false)
      for path in [expected.path, canonical] {
        _ = try StorageProtectionPath.validate(path, expected: expected, allowMissing: false)
        assertions += 1
      }
      try refused(parent.appendingPathComponent("other").path, expected: expected)
      try refused("relative/peerlink-media-v1", expected: expected)
      try refused(expected.path + "\0", expected: expected)
      try fm.removeItem(at: expected)
      for target in [parent, parent.appendingPathComponent("absent")] {
        try fm.createSymbolicLink(at: expected, withDestinationURL: target)
        try refused(expected.path, expected: expected)
        try fm.removeItem(at: expected)
      }
      try bytes.write(to: expected)
      try refused(expected.path, expected: expected)
      try fm.removeItem(at: expected)
      assert(mkfifo(expected.path, 0o600) == 0)
      try refused(expected.path, expected: expected)
      let preserved = try Data(contentsOf: sentinel)
      assert(preserved == bytes); assertions += 1
    }
    print("Storage protection path regression: PASS (\(assertions) assertions)")
  }
}
