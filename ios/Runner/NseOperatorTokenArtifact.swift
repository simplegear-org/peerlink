// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// Runner-owned operator artifact. Never reads identity, Keychain or app storage.
struct NseOperatorTokenArtifact {
  let root: URL
  var file: URL { root.appendingPathComponent("peerlink-nse-operator-token.txt") }
  var staging: URL { root.appendingPathComponent("peerlink-nse-operator-stage", isDirectory: true) }

  init(root: URL = FileManager.default.temporaryDirectory) { self.root = root }

  func remove(log: (String) -> Void) {
    for owned in [file, staging] {
      do { try FileManager.default.removeItem(at: owned) } catch let error as NSError
        where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
      {
        // Ordinary builds normally have no acceptance artifacts.
      } catch { log("NSE operator artifact cleanup failed") }
    }
  }

  #if PEERLINK_NSE_ACCEPTANCE_TOKEN_EXPORT
    func write(_ token: Data, log: (String) -> Void) throws {
      guard !token.isEmpty else { return }
      let manager = FileManager.default
      var directoryAttributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
      var fileAttributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
      #if os(iOS)
        directoryAttributes[.protectionKey] = FileProtectionType.complete
        fileAttributes[.protectionKey] = FileProtectionType.complete
      #endif
      // Fail closed on stale staging (including symlinks). Startup removes it.
      try manager.createDirectory(
        at: staging, withIntermediateDirectories: false, attributes: directoryAttributes)
      defer {
        do { try manager.removeItem(at: staging) } catch {
          log("nse_acceptance_token_staging_cleanup_fail")
        }
      }
      let pending = staging.appendingPathComponent("token")
      // Protection and 0600 apply at creation, before writing any token bytes.
      guard manager.createFile(atPath: pending.path, contents: nil, attributes: fileAttributes)
      else { throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError) }
      let handle = try FileHandle(forWritingTo: pending)
      defer {
        do { try handle.close() } catch { log("nse_acceptance_token_close_fail") }
      }
      let text = token.map { String(format: "%02x", $0) }.joined()
      try handle.write(contentsOf: Data(text.utf8))
      try handle.synchronize()
      // Atomic same-filesystem replacement; never follows destination symlinks.
      guard rename(pending.path, file.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    }
  #endif
}
