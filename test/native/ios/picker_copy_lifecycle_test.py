# SPDX-License-Identifier: MPL-2.0
"""Compile the actual patched Foundation copy function, using synthetic files."""
from pathlib import Path
import subprocess
import tempfile
import unittest
import sys


@unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS Foundation and xcrun swiftc')
class PickerCopyLifecycleTest(unittest.TestCase):
    def test_unique_copies_and_failure_preserve_sources(self):
        root = Path(__file__).resolve().parents[3]
        source = (root / "third_party/file_picker_darwin/darwin/file_picker_darwin/"
                  "Sources/file_picker_darwin/IOSFilePickerHandler.swift").read_text()
        method = source.split("    private func copyToTemporaryDirectory", 1)[1]
        method = "func copyToTemporaryDirectory" + method.split("\n    /// Some", 1)[0]
        harness = r'''
import Foundation
func resolveActualFile(at url: URL) -> URL? { url }
COPY_METHOD
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let source = root.appendingPathComponent(UUID().uuidString + ".jpg")
try Data([1, 2, 3]).write(to: source)
let legacy = FileManager.default.temporaryDirectory.appendingPathComponent(source.lastPathComponent)
try Data([9, 8, 7]).write(to: legacy)
defer { try? FileManager.default.removeItem(at: legacy) }
let a = copyToTemporaryDirectory(source)!
let b = copyToTemporaryDirectory(source)!
defer {
  try? FileManager.default.removeItem(at: a.deletingLastPathComponent())
  try? FileManager.default.removeItem(at: b.deletingLastPathComponent())
}
precondition(a != b)
precondition(a.deletingLastPathComponent() != b.deletingLastPathComponent())
precondition(try! Data(contentsOf: a) == Data([1, 2, 3]))
precondition(try! Data(contentsOf: b) == Data([1, 2, 3]))
precondition(try! Data(contentsOf: legacy) == Data([9, 8, 7]))
precondition(try! Data(contentsOf: source) == Data([1, 2, 3]))
precondition(copyToTemporaryDirectory(root.appendingPathComponent("missing")) == nil)
'''.replace("COPY_METHOD", method)
        with tempfile.TemporaryDirectory(prefix="peerlink-picker-native-") as temp:
            generated = Path(temp) / "main.swift"
            generated.write_text(harness)
            binary = Path(temp) / "fixture"
            subprocess.run([
                "xcrun", "swiftc", "-module-cache-path", str(Path(temp) / "modules"),
                str(generated), "-o", str(binary),
            ], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
