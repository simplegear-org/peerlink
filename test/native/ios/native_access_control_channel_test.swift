// SPDX-License-Identifier: MPL-2.0
// Flutter stubs exercise actual channel lifecycle without a runtime or Keychain.
import Foundation

class UIViewController {}
class FlutterViewController: UIViewController {
  let binaryMessenger = NSObject()
}
struct FlutterMethodCall {
  let method: String
  let arguments: Any?
}
struct FlutterError {
  let code: String
  let message: String
  let details: Any?
}
let FlutterMethodNotImplemented = NSObject()
final class FlutterMethodChannel {
  static var created: [FlutterMethodChannel] = []
  let messenger: NSObject
  var handler: ((FlutterMethodCall, @escaping (Any?) -> Void) -> Void)?
  init(name: String, binaryMessenger: NSObject) {
    messenger = binaryMessenger
    Self.created.append(self)
  }
  func setMethodCallHandler(_ handler: ((FlutterMethodCall, @escaping (Any?) -> Void) -> Void)?) {
    self.handler = handler
  }
}
struct NativeBlockedPeerProjection {
  static var unavailable = false
  static var peers: [String] = []
  func read() throws -> [String] {
    if Self.unavailable { throw NSError(domain: "fixture", code: 1) }
    return Self.peers
  }
  func write(_ peers: [String]) throws {
    _ = try read()
    Self.peers = peers
  }
}
@main struct NativeAccessControlChannelTests {
  static func main() {
    let owner = AccessControlChannel.shared
    let first = FlutterViewController()
    owner.configure(rootViewController: nil)
    precondition(FlutterMethodChannel.created.isEmpty)
    owner.configure(rootViewController: first)
    owner.configure(rootViewController: first)
    precondition(FlutterMethodChannel.created.count == 1)
    let old = FlutterMethodChannel.created[0]
    let second = FlutterViewController()
    owner.configure(rootViewController: second)
    precondition(FlutterMethodChannel.created.count == 2)
    precondition(old.handler == nil)
    let current = FlutterMethodChannel.created[1]
    precondition(current.messenger === second.binaryMessenger)
    current.handler!(FlutterMethodCall(method: "syncBlockedPeers", arguments: [" peer "])) {
      precondition($0 == nil)
    }
    precondition(owner.isBlocked(peerId: "peer"))
    NativeBlockedPeerProjection.unavailable = true
    precondition(owner.isBlocked(peerId: "other"))
    current.handler!(FlutterMethodCall(method: "syncBlockedPeers", arguments: [])) {
      precondition(($0 as? FlutterError)?.code == "native_storage_unavailable")
    }
    precondition(NativeBlockedPeerProjection.peers == ["peer"])
    print("native access-control channel: PASS (idempotence, rebind, fail-closed)")
  }
}
