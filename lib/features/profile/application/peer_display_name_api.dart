// SPDX-License-Identifier: MPL-2.0

abstract interface class PeerDisplayNameApi {
  String displayNameFor(
    String? peerId, {
    bool compact = true,
    String? profileNameHint,
  });
  Stream<String> get updatesStream;
  Iterable<String> get knownPeerIds;
}
