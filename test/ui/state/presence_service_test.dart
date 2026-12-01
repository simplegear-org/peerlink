import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/node/peer_presence.dart';
import 'package:peerlink/ui/state/presence_service.dart';

void main() {
  test('updates only the listenable for the changed peer', () async {
    final presence = _PresenceApi();
    final service = PresenceService(presence: presence);
    final alice = service.snapshotForPeer('alice');
    final bob = service.snapshotForPeer('bob');
    var aliceUpdates = 0;
    var bobUpdates = 0;
    alice.addListener(() => aliceUpdates++);
    bob.addListener(() => bobUpdates++);

    final observedAt = DateTime(2026, 9, 30, 12);
    presence.updates.add(
      PeerPresenceUpdate(
        peerId: 'alice',
        isOnline: false,
        observedAt: observedAt,
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(alice.value.isOnline, isFalse);
    expect(alice.value.lastSeenAt, observedAt);
    expect(aliceUpdates, 1);
    expect(bobUpdates, 0);

    await service.dispose();
    await presence.dispose();
  });
}

class _PresenceApi implements PresenceApi {
  final StreamController<PeerPresenceUpdate> updates =
      StreamController<PeerPresenceUpdate>.broadcast();

  @override
  Stream<PeerPresenceUpdate> get peerPresenceStream => updates.stream;

  Future<void> dispose() => updates.close();
}
