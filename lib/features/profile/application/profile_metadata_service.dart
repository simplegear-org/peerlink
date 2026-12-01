// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:async';

import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/features/contacts/application/contact_profile_api.dart';
import 'package:peerlink/features/profile/application/profile_metadata_api.dart';
import 'package:peerlink/features/profile/application/profile_metadata_inbound_handler.dart';
import 'package:peerlink/features/profile/application/peer_profile_api.dart';
import 'package:peerlink/features/profile/application/peer_profile_store.dart';
import 'package:peerlink/features/profile/application/profile_store.dart';
import 'package:peerlink/features/profile/application/profile_peer_metadata_store.dart';
import 'package:peerlink/features/profile/application/profile_transport.dart';
import 'package:peerlink/features/profile/domain/profile.dart';
import 'package:peerlink/features/profile/domain/peer_profile.dart';

class ProfileUsernameUpdate {
  const ProfileUsernameUpdate(this.username, this.about, this.updatedAtMs);
  final String username;
  final String? about;
  final int updatedAtMs;
}

/// Owns local display-name persistence and profile username transport.
class ProfileMetadataService
    implements
        ProfileMetadataApi,
        ProfileMetadataInboundHandler,
        PeerProfileApi {
  ProfileMetadataService({
    required ProfileStore store,
    required ProfilePeerMetadataStore peerMetadataStore,
    required PeerProfileStore peerProfiles,
    required ProfileTransport transport,
    required ContactProfileApi contacts,
    void Function(String event)? diagnosticLogger,
    Future<void> Function(Future<void> Function())? serializeIncoming,
    Future<({PeerProfile? profile, int updatedAtMs})> Function(String)?
    readIncomingState,
  }) : _store = store,
       _peerMetadataStore = peerMetadataStore,
       _peerProfiles = peerProfiles,
       _transport = transport,
       _contacts = contacts,
       _diagnosticLogger = diagnosticLogger ?? _defaultDiagnosticLogger,
       _serializeIncoming = serializeIncoming ?? ((operation) => operation()),
       _readIncomingState = readIncomingState;

  final Future<void> Function(Future<void> Function()) _serializeIncoming;
  final Future<({PeerProfile? profile, int updatedAtMs})> Function(String)?
  _readIncomingState;

  static ProfileUsernameUpdate decodeUsernameUpdate(String raw) {
    if (raw.length > 4096) {
      throw const FormatException('Profile control exceeds bound');
    }
    final value = jsonDecode(raw);
    if (value is! Map ||
        value['type'] != 'username_update' ||
        value['v'] != 1 ||
        value['username'] is! String) {
      throw const FormatException('Invalid profile control');
    }
    final updatedAt = value['updatedAtMs'] is int
        ? value['updatedAtMs'] as int
        : int.tryParse('${value['updatedAtMs']}') ?? 0;
    if (updatedAt <= 0) {
      throw const FormatException('Invalid profile timestamp');
    }
    return ProfileUsernameUpdate(
      Profile.normalizeDisplayName(value['username']),
      value['about'] is String ? Profile.normalizeAbout(value['about']) : null,
      updatedAt,
    );
  }

  final StreamController<String> _updates =
      StreamController<String>.broadcast();
  Stream<String> get updatesStream => _updates.stream;
  StreamSubscription<String>? _groupSubscription;
  Iterable<String> Function() _groupPeerIds = () => const <String>[];
  bool Function() _networkReady = () => true;
  final Set<String> _syncedGroupPeers = <String>{};
  final Map<String, Future<void>> _groupSyncInFlight = {};
  final Map<String, int> _groupSyncAttempts = {};
  bool _disposed = false;

  /// Composition supplies current, authorized group membership; Profile owns
  /// transport and never adds these peers to Contacts.
  void bindGroupPeers({
    required Stream<String> updates,
    required Iterable<String> Function() peerIds,
    required bool Function() networkReady,
  }) {
    _groupPeerIds = peerIds;
    _networkReady = networkReady;
    _groupSubscription = updates.listen((_) => synchronizeGroupPeers());
  }

  void synchronizeGroupPeers() {
    if (_disposed || !_networkReady()) return;
    final peers = _groupPeerIds()
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty && id != _transport.peerId)
        .toSet();
    _syncedGroupPeers.retainAll(peers);
    _groupSyncAttempts.removeWhere((peer, _) => !peers.contains(peer));
    for (final peer in peers) {
      if (_syncedGroupPeers.contains(peer) ||
          _groupSyncInFlight.containsKey(peer) ||
          (_groupSyncAttempts[peer] ?? 0) >= 3) {
        continue;
      }
      _groupSyncAttempts.update(peer, (count) => count + 1, ifAbsent: () => 1);
      final operation = () async {
        try {
          if (await _sendProfile(peer)) {
            if (!_disposed && _groupPeerIds().contains(peer)) {
              _syncedGroupPeers.add(peer);
            }
          } else {
            _diagnosticLogger('profile_group_sync_failed');
          }
        } finally {
          _groupSyncInFlight.remove(peer);
        }
      }();
      _groupSyncInFlight[peer] = operation;
      unawaited(
        operation.catchError((Object _) {
          _diagnosticLogger('profile_group_sync_unexpected_failure');
        }),
      );
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await _groupSubscription?.cancel();
    await Future.wait(
      _groupSyncInFlight.values.map(
        (operation) => operation.catchError((Object _) {
          _diagnosticLogger('profile_group_sync_dispose_failure');
        }),
      ),
    );
    await _updates.close();
  }

  final ProfileStore _store;
  final ProfilePeerMetadataStore _peerMetadataStore;
  final PeerProfileStore _peerProfiles;
  final ProfileTransport _transport;
  final ContactProfileApi _contacts;
  final void Function(String event) _diagnosticLogger;

  @override
  String get displayName => _store.profile.displayName;

  @override
  String get about => _store.profile.about;

  @override
  Future<void> updateDisplayName(String value) async {
    final normalized = Profile.normalizeDisplayName(value);
    await _store.save(_store.profile.copyWith(displayName: normalized));
    if (!_disposed) _updates.add(_transport.peerId);
    _scheduleProfileBroadcast();
  }

  @override
  Future<void> updateAbout(String value) async {
    final normalized = Profile.normalizeAbout(value);
    await _store.save(_store.profile.copyWith(about: normalized));
    if (!_disposed) _updates.add(_transport.peerId);
    _scheduleProfileBroadcast();
  }

  @override
  Future<void> sendLocalDisplayNameToPeer(String peerId) async {
    final recipient = peerId.trim();
    if (recipient.isEmpty || recipient == _transport.peerId) return;
    if (!await _sendProfile(recipient)) {
      _diagnosticLogger('profile_direct_sync_failed');
    }
  }

  void _scheduleProfileBroadcast() {
    unawaited(
      _broadcastProfile().catchError((Object _) {
        _diagnosticLogger('profile_broadcast_unexpected_failure');
      }),
    );
  }

  Future<void> _broadcastProfile() async {
    var failed = false;
    for (final peerId in {..._contacts.knownPeerIds, ..._groupPeerIds()}) {
      if (peerId.trim().isEmpty || peerId == _transport.peerId) continue;
      if (!await _sendProfile(peerId)) {
        failed = true;
      }
    }
    if (failed) {
      _diagnosticLogger('profile_broadcast_failed');
    }
  }

  Future<bool> _sendProfile(String peerId) async {
    try {
      await _transport.sendControlMessage(
        peerId,
        kind: 'profileUsername',
        text: jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': displayName,
          'about': about,
          'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  static void _defaultDiagnosticLogger(String event) {
    AppFileLogger.log(
      '[profile] best_effort_failure event=$event',
      name: 'profile',
      diagnostic: true,
    );
  }

  @override
  Future<void> handleIncomingUsernameUpdate(
    String senderPeerId,
    String payloadRaw,
  ) => _serializeIncoming(
    () => _handleIncomingUsernameUpdate(senderPeerId, payloadRaw),
  );

  Future<void> _handleIncomingUsernameUpdate(
    String senderPeerId,
    String payloadRaw,
  ) async {
    final sender = senderPeerId.trim();
    if (sender.isEmpty) return;
    try {
      final update = decodeUsernameUpdate(payloadRaw);
      final username = update.username;
      final persisted = await _readIncomingState?.call(sender);
      final current =
          persisted?.profile ?? _peerProfiles.profileForPeer(sender);
      final remoteAbout = update.about ?? current?.about ?? '';
      final updatedAtMs = update.updatedAtMs;
      if (updatedAtMs <=
          (persisted?.updatedAtMs ??
              _peerMetadataStore.usernameUpdatedAtMs(sender))) {
        return;
      }
      await _peerProfiles.save(
        PeerProfile(
          peerId: sender,
          displayName: username,
          about: remoteAbout,
          updatedAtMs: updatedAtMs,
        ),
      );
      if (_contacts.hasContact(sender)) {
        await _contacts.applyRemoteUsername(peerId: sender, username: username);
      }
      await _persistUpdatedAt(sender, updatedAtMs);
      if (!_disposed) _updates.add(sender);
    } on FormatException {
      // Ignore invalid remote profile metadata.
    } catch (_) {
      // Ignore malformed profile metadata.
    }
  }

  Future<void> _persistUpdatedAt(String peerId, int updatedAtMs) async {
    await _peerMetadataStore.saveUsernameUpdatedAtMs(peerId, updatedAtMs);
  }

  @override
  PeerProfile? profileForPeer(String peerId) =>
      _peerProfiles.profileForPeer(peerId);
}
