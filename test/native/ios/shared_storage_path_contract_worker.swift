// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Host transport only: real production path/readiness/lease owners, synthetic
/// container. The Class C label is NOT evidence of physical file protection.
@main struct SharedStoragePathContractWorker {
  static func main() throws {
    let container = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    var lease: SharedStorageLease?
    var token: String?
    while let line = readLine() {
      let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
      var reply: [String: Any]
      do {
        if request["method"] as? String == "release" {
          if token == request["token"] as? String { lease?.release(); lease = nil; token = nil }
          reply = ["released": true]
        } else {
          guard lease == nil else { throw SharedStorageError.busy }
          let readyOnly = request["requireReady"] as? Bool == true
          let acquired = try SharedStorageLease(container: container, exclusive: !readyOnly)
          do {
            let root = try SharedStoragePaths.root(container: container, create: !readyOnly)
            let ready = SharedStoragePaths.nativeReady(root: root)
            guard !readyOnly || ready else { throw SharedStorageError.missing }
            reply = ["root": try SharedStoragePaths.canonicalRootPath(root, parent: container),
              "ready": ready, "protection": "class_c"]
            lease = acquired; token = request["token"] as? String
          } catch { acquired.release(); throw error }
        }
      } catch {
        reply = ["failure": SharedStorageFailure.details(error, stage: .root)]
      }
      let data = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
      print(String(decoding: data, as: UTF8.self))
      fflush(stdout)
    }
    lease?.release()
  }
}
