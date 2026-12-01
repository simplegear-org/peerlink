// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/node/node_capability_apis.dart';
import '../../core/node/peer_presence.dart';

class PresenceService {
  final PresenceApi presence;
  final Map<String, bool> _peerOnline = {};
  final Map<String, DateTime> _peerLastSeen = {};
  final StreamController<String> _updatesController =
      StreamController<String>.broadcast();
  final Map<String, ValueNotifier<PeerPresenceSnapshot>> _peerSnapshots =
      <String, ValueNotifier<PeerPresenceSnapshot>>{};
  StreamSubscription<PeerPresenceUpdate>? _presenceSubscription;
  Timer? _minuteClock;

  PresenceService({required this.presence}) {
    _presenceSubscription = presence.peerPresenceStream.listen((update) {
      _peerOnline[update.peerId] = update.isOnline;
      if (update.isOnline) {
        _peerLastSeen.remove(update.peerId);
      } else {
        _peerLastSeen[update.peerId] = update.lastSeenAt ?? update.observedAt;
      }
      _snapshotFor(update.peerId).value = PeerPresenceSnapshot(
        isOnline: _peerOnline[update.peerId] ?? false,
        lastSeenAt: _peerLastSeen[update.peerId],
      );
      _updatesController.add(update.peerId);
    });
    _minuteClock = Timer.periodic(const Duration(minutes: 1), (_) {
      for (final snapshot in _peerSnapshots.values) {
        snapshot.value = snapshot.value.nextMinute();
      }
    });
  }

  Stream<String> get updatesStream => _updatesController.stream;

  bool isPeerOnline(String peerId) => _peerOnline[peerId] ?? false;

  DateTime? peerLastSeenAt(String peerId) => _peerLastSeen[peerId];

  ValueListenable<PeerPresenceSnapshot> snapshotForPeer(String peerId) =>
      _snapshotFor(peerId);

  ValueNotifier<PeerPresenceSnapshot> _snapshotFor(String peerId) {
    return _peerSnapshots.putIfAbsent(
      peerId,
      () => ValueNotifier<PeerPresenceSnapshot>(
        PeerPresenceSnapshot(
          isOnline: _peerOnline[peerId] ?? false,
          lastSeenAt: _peerLastSeen[peerId],
        ),
      ),
    );
  }

  Future<void> dispose() async {
    _minuteClock?.cancel();
    await _presenceSubscription?.cancel();
    await _updatesController.close();
    for (final snapshot in _peerSnapshots.values) {
      snapshot.dispose();
    }
    _peerSnapshots.clear();
  }
}

class PeerPresenceSnapshot {
  const PeerPresenceSnapshot({
    required this.isOnline,
    required this.lastSeenAt,
  });

  final bool isOnline;
  final DateTime? lastSeenAt;

  PeerPresenceSnapshot nextMinute() =>
      PeerPresenceSnapshot(isOnline: isOnline, lastSeenAt: lastSeenAt);
}
