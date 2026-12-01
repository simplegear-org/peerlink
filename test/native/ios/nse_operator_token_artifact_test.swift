// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import Foundation

@main
struct NseOperatorTokenArtifactTests {
  static func expectContents(_ url: URL, _ expected: String) throws {
    let actual = try String(contentsOf: url, encoding: .utf8)
    precondition(actual == expected)
  }

  static func main() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    let artifact = NseOperatorTokenArtifact(root: root)
    var diagnostics: [String] = []
    let log: (String) -> Void = { diagnostics.append($0) }
    let unrelated = root.appendingPathComponent("unrelated")
    try Data("preserve".utf8).write(to: unrelated)

    // A destination symlink must be replaced, never written through.
    try manager.createSymbolicLink(at: artifact.file, withDestinationURL: unrelated)
    try artifact.write(Data([0x01, 0xfe]), log: log)
    try expectContents(artifact.file, "01fe")
    try expectContents(unrelated, "preserve")
    let attributes = try manager.attributesOfItem(atPath: artifact.file.path)
    precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    precondition(attributes[.type] as? FileAttributeType == .typeRegular)
    precondition(!manager.fileExists(atPath: artifact.staging.path))
    try artifact.write(Data([0x02]), log: log)
    try expectContents(artifact.file, "02")

    // Existing directories are untrusted too: do not follow a planted child.
    try manager.createDirectory(at: artifact.staging, withIntermediateDirectories: false)
    try manager.createSymbolicLink(
      at: artifact.staging.appendingPathComponent("token"), withDestinationURL: unrelated)
    do {
      try artifact.write(Data([0xff]), log: log)
      preconditionFailure("Existing staging accepted")
    } catch {
      artifact.remove(log: log)
    }
    try expectContents(unrelated, "preserve")

    // A stale staging symlink fails closed, including on locked/write errors.
    try manager.createSymbolicLink(at: artifact.staging, withDestinationURL: root)
    do {
      try artifact.write(Data([0xff]), log: log)
      preconditionFailure("Stale staging accepted")
    } catch {
      artifact.remove(log: log)
    }
    precondition(!manager.fileExists(atPath: artifact.file.path))
    precondition(!manager.fileExists(atPath: artifact.staging.path))
    try expectContents(unrelated, "preserve")
    artifact.remove(log: log)
    precondition(diagnostics.isEmpty)
    try manager.removeItem(at: root)
    print("NSE operator artifact: PASS (permissions, replacement, symlinks, failure, cleanup)")
  }
}
