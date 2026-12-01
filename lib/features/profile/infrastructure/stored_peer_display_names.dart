// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/profile/application/peer_display_name_service.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';

/// Storage-only adapter usable by the existing foreground/headless owners.
/// It does not create a runtime, persist labels or add contacts.
class StoredPeerDisplayNames {
  static PeerDisplayNameService create(StorageService storage) {
    final profiles = SettingsPeerProfileStore(storage: storage);
    return PeerDisplayNameService(
      contactNameFor: (peerId) {
        final raw = storage.getContacts().get(peerId);
        return raw is Map && raw['name'] is String
            ? raw['name'] as String
            : null;
      },
      profileNameFor: (peerId) => profiles.profileForPeer(peerId)?.displayName,
      knownPeerIds: () => {
        ...storage.getContacts().keys,
        ...profiles.knownPeerIds,
      },
    );
  }
}
