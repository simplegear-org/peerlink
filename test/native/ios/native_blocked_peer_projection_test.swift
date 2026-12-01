// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit

@main struct NativeBlockedPeerProjectionTests {
  static func main() throws {
    let suite = "peerlink-native-privacy-fixture-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = Data(repeating: 7, count: 32)
    let legacy = "peerlink.blocked_peers.native.v1"
    let sealed = "peerlink.blocked_peers.native.sealed.v1"
    var fail = false
    var creates = 0
    let projection = NativeBlockedPeerProjection(defaults: defaults, keyProvider: { create in
      if create { creates += 1 }
      if fail { throw NSError(domain: "fixture", code: 1) }
      return key
    })
    func mustFail(_ action: () throws -> Void) {
      do { try action(); preconditionFailure("Expected failure") } catch {}
    }
    let initial = try projection.read()
    precondition(initial.isEmpty)
    precondition(creates == 0)
    defaults.set(["PRIVATE_PEER_CANARY"], forKey: legacy)
    fail = true
    mustFail { _ = try projection.read() }
    precondition(defaults.stringArray(forKey: legacy) == ["PRIVATE_PEER_CANARY"])
    precondition(defaults.object(forKey: sealed) == nil)
    fail = false
    let migrated = try projection.read()
    precondition(migrated == ["PRIVATE_PEER_CANARY"])
    precondition(defaults.object(forKey: legacy) == nil)
    let first = defaults.data(forKey: sealed)!
    precondition(first.range(of: Data("PRIVATE_PEER_CANARY".utf8)) == nil)
    let reopened = NativeBlockedPeerProjection(defaults: defaults, keyProvider: { _ in key })
    let restored = try reopened.read()
    precondition(restored == migrated)
    try projection.write(migrated)
    precondition(first != defaults.data(forKey: sealed))
    let saved = defaults.data(forKey: sealed)!
    let noKey = NativeBlockedPeerProjection(defaults: defaults, keyProvider: { create in
      precondition(!create)
      throw NSError(domain: "fixture", code: 1)
    })
    mustFail { try noKey.write([]) }
    precondition(defaults.data(forKey: sealed) == saved)
    let wrongKey = NativeBlockedPeerProjection(defaults: defaults, keyProvider: { _ in Data(repeating: 8, count: 32) })
    mustFail { _ = try wrongKey.read() }
    var corrupt = saved
    corrupt[corrupt.count - 1] ^= 1
    defaults.set(corrupt, forKey: sealed)
    mustFail { try projection.write([]) }
    precondition(defaults.data(forKey: sealed) == corrupt)
    defaults.set(saved, forKey: sealed)
    // Interrupted migration: authenticated same legacy projection may retire;
    // a conflicting legacy value is preserved for explicit recovery.
    defaults.set(migrated, forKey: legacy)
    let resumed = try projection.read()
    precondition(resumed == migrated)
    precondition(defaults.object(forKey: legacy) == nil)
    defaults.set(["different"], forKey: legacy)
    mustFail { _ = try projection.read() }
    precondition(defaults.stringArray(forKey: legacy) == ["different"])
    defaults.removeObject(forKey: legacy)
    mustFail { try projection.write(Array(repeating: "peer", count: 10001)) }
    try projection.write([])
    let empty = try reopened.read()
    precondition(empty.isEmpty)
    precondition(defaults.data(forKey: sealed) != nil)
    var storageAvailable = false
    let unavailableDefaults = NativeBlockedPeerProjection(defaults: defaults,
      keyProvider: { _ in key }, synchronize: { storageAvailable })
    let beforeFailure = defaults.data(forKey: sealed)
    mustFail { _ = try unavailableDefaults.read() }
    mustFail { try unavailableDefaults.write(["new"]) }
    precondition(defaults.data(forKey: sealed) == beforeFailure)
    storageAvailable = true
    let available = try unavailableDefaults.read()
    precondition(available.isEmpty)
    // A failed persist must retain legacy evidence; later reads retry flushing.
    defaults.removeObject(forKey: sealed)
    defaults.set(["legacy"], forKey: legacy)
    var flushes = 0
    let interrupted = NativeBlockedPeerProjection(defaults: defaults,
      keyProvider: { _ in key }, synchronize: {
        flushes += 1
        return flushes != 2
      })
    mustFail { _ = try interrupted.read() }
    precondition(defaults.stringArray(forKey: legacy) == ["legacy"])
    precondition(defaults.data(forKey: sealed) != nil)
    let retried = try interrupted.read()
    precondition(retried == ["legacy"])
    precondition(defaults.object(forKey: legacy) == nil)
    print("native blocked-peer projection: PASS (migration, crypto, restart, key failure, corruption, bounds)")
  }
}
