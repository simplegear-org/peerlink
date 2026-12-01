// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/features/contacts/application/contact_profile_api.dart';
import 'package:peerlink/features/moderation/application/access_policy_api.dart';
import 'package:peerlink/features/profile/application/peer_profile_api.dart';
import 'package:peerlink/features/profile/application/profile_metadata_api.dart';
import 'package:peerlink/features/profile/application/peer_display_name_service.dart';

class PeerProfileReadModel {
  const PeerProfileReadModel({
    required this.peerId,
    required this.displayName,
    required this.username,
    required this.contactDisplayName,
    required this.about,
    required this.isContact,
    required this.isBlocked,
    required this.isLocalPeer,
    this.resolvedDisplayName,
  });

  final String peerId;

  /// Remote PeerLink profile name, or the local Profile name for self.
  final String username;
  final String displayName;
  final String? contactDisplayName;
  final String about;
  final bool isContact;
  final bool isBlocked;
  final bool isLocalPeer;
  final String? resolvedDisplayName;

  bool get hasAbout => about.isNotEmpty;

  /// Prefers a local contact name over remote profile data.
  String get preferredDisplayName =>
      resolvedDisplayName ??
      PeerDisplayNameService.resolve(
        peerId: peerId,
        contactName: contactDisplayName,
        profileName: username,
      );

  /// Keeps an absent remote username explicit for contacts/self, while an
  /// unknown non-contact remains identifiable by its safe Peer ID fallback.
  String get usernameDisplayName {
    if (username.isNotEmpty) return username;
    return isContact || isLocalPeer ? '' : displayName;
  }
}

/// Provides a presentation-ready snapshot of a remote peer profile.
abstract interface class PeerProfileReadApi {
  PeerProfileReadModel readForPeer(String peerId);

  Stream<String> get updatesStream;
}

class PeerProfileReadService implements PeerProfileReadApi {
  PeerProfileReadService({
    required PeerProfileApi profiles,
    required ContactProfileApi contacts,
    required AccessPolicyApi accessPolicy,
    required ProfileMetadataApi localProfile,
    required String localPeerId,
    PeerDisplayNameApi? displayNames,
    this.updatesStream = const Stream<String>.empty(),
  }) : _profiles = profiles,
       _contacts = contacts,
       _accessPolicy = accessPolicy,
       _localProfile = localProfile,
       _localPeerId = localPeerId.trim(),
       _displayNames =
           displayNames ??
           PeerDisplayNameService(
             contactNameFor: contacts.contactDisplayNameFor,
             profileNameFor: (peerId) =>
                 profiles.profileForPeer(peerId)?.displayName,
           );

  @override
  final Stream<String> updatesStream;

  final PeerProfileApi _profiles;
  final ContactProfileApi _contacts;
  final AccessPolicyApi _accessPolicy;
  final ProfileMetadataApi _localProfile;
  final String _localPeerId;
  final PeerDisplayNameApi _displayNames;

  @override
  PeerProfileReadModel readForPeer(String peerId) {
    final normalizedPeerId = peerId.trim();
    final isLocalPeer =
        normalizedPeerId.isNotEmpty && normalizedPeerId == _localPeerId;
    if (isLocalPeer) {
      final localName = _localProfile.displayName.trim();
      return PeerProfileReadModel(
        peerId: normalizedPeerId,
        username: localName,
        displayName: localName.isEmpty
            ? _shortPeerId(normalizedPeerId)
            : localName,
        contactDisplayName: null,
        about: _localProfile.about.trim(),
        isContact: false,
        isBlocked: false,
        isLocalPeer: true,
      );
    }
    final remoteProfile = _profiles.profileForPeer(normalizedPeerId);
    final remoteName = remoteProfile?.displayName.trim() ?? '';
    return PeerProfileReadModel(
      peerId: normalizedPeerId,
      username: remoteName,
      resolvedDisplayName: _displayNames.displayNameFor(normalizedPeerId),
      displayName: remoteName.isEmpty
          ? _shortPeerId(normalizedPeerId)
          : remoteName,
      contactDisplayName: _contacts.contactDisplayNameFor(normalizedPeerId),
      about: remoteProfile?.about.trim() ?? '',
      isContact: _contacts.hasContact(normalizedPeerId),
      isBlocked: _accessPolicy.isBlocked(normalizedPeerId),
      isLocalPeer: false,
    );
  }

  String _shortPeerId(String peerId) {
    return PeerDisplayNameService.resolve(peerId: peerId);
  }
}
