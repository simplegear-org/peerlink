// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin

enum StorageProtectionPathError: Error { case invalidRoot, missing }

/// The plugin owns the OS-selected parent. A missing leaf is legitimate before
/// creation; realpath of that leaf is required only once it actually exists.
enum StorageProtectionPath {
  static func validate(_ path: String, expected: URL, allowMissing: Bool) throws -> URL {
    guard path.hasPrefix("/"), !path.contains("\0") else {
      throw StorageProtectionPathError.invalidRoot
    }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    let parent = try physicalPath(expected.deletingLastPathComponent())
    let canonical = parent + "/" + expected.lastPathComponent
    guard root.path == expected.standardizedFileURL.path || root.path == canonical else {
      throw StorageProtectionPathError.invalidRoot
    }
    var info = stat()
    if lstat(root.path, &info) != 0 {
      let code = errno
      if code == ENOENT {
        guard allowMissing else { throw StorageProtectionPathError.missing }
        return root
      }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    guard info.st_mode & S_IFMT == S_IFDIR,
          try physicalPath(root) == canonical else {
      throw StorageProtectionPathError.invalidRoot
    }
    return root
  }

  private static func physicalPath(_ url: URL) throws -> String {
    guard let value = url.withUnsafeFileSystemRepresentation({ path in
      path.flatMap { realpath($0, nil) }
    }) else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { free(value) }
    return String(cString: value)
  }
}
