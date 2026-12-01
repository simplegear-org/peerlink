// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/profile/application/peer_profile_store.dart';
import 'package:peerlink/features/profile/domain/peer_profile.dart';
import 'package:peerlink/features/profile/application/profile_metadata_service.dart';

class SettingsPeerProfileStore implements PeerProfileStore {
  static const String _storageKey = 'peerlink.remote_profiles.v1';

  SettingsPeerProfileStore({required StorageService storage})
    : _settings = storage.getSettings();

  final ApplicationStateBox _settings;

  Future<String?> readBoundedDisplayName(String peerId) async =>
      (await readBoundedProfile(peerId))?.displayName;

  Future<PeerProfile?> readBoundedProfile(String peerId) async {
    final raw = await _settings.readBoundedPath([_storageKey, peerId]);
    return raw is Map<String, dynamic>
        ? PeerProfile.fromJson(peerId, raw)
        : null;
  }

  Future<({PeerProfile? profile, int updatedAtMs})> readIncomingState(
    String peerId,
  ) async {
    final stamp = await _settings.readBoundedPath([
      'peer_profile_username_updated_at_v1',
      peerId,
    ]);
    return (
      profile: await readBoundedProfile(peerId),
      updatedAtMs: stamp is int ? stamp : int.tryParse('${stamp ?? 0}') ?? 0,
    );
  }

  Iterable<String> get knownPeerIds {
    final raw = _settings.get(_storageKey);
    return raw is Map ? raw.keys.whereType<String>() : const <String>[];
  }

  @override
  PeerProfile? profileForPeer(String peerId) {
    final normalized = peerId.trim();
    final raw = _settings.get(_storageKey);
    if (normalized.isEmpty || raw is! Map || raw[normalized] is! Map) {
      return null;
    }
    try {
      return PeerProfile.fromJson(
        normalized,
        Map<String, dynamic>.from(raw[normalized] as Map),
      );
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> save(PeerProfile profile) async {
    await _settings.updateBoundedPaths([
      [_storageKey, profile.peerId],
    ], (_) => [profile.toJson()]);
  }

  /// Marker is last: interrupted profile/contact writes are repaired by replay.
  /// Shared mutation lease excludes foreground writes throughout this workflow.
  Future<void> commitBoundedUsername(
    String peerId,
    ProfileUsernameUpdate update, {
    required void Function() check,
    required Future<void> Function(String username) applyContact,
  }) => _settings.withMutationLock(() async {
    check();
    const marker = 'peer_profile_username_updated_at_v1';
    final stamp = await _settings.readBoundedPath([marker, peerId]);
    final previous = stamp is int ? stamp : int.tryParse('${stamp ?? 0}') ?? 0;
    check();
    if (update.updatedAtMs <= previous) return;
    final current = await readBoundedProfile(peerId);
    check();
    await _settings.updateBoundedPaths(
      [
        [_storageKey, peerId],
      ],
      (_) {
        check();
        return [
          PeerProfile(
            peerId: peerId,
            displayName: update.username,
            about: update.about ?? current?.about ?? '',
            updatedAtMs: update.updatedAtMs,
          ).toJson(),
        ];
      },
    );
    check();
    await applyContact(update.username);
    check();
    await _settings.updateBoundedPaths(
      [
        [marker, peerId],
      ],
      (_) {
        check();
        return [update.updatedAtMs];
      },
    );
    check();
  });
}
