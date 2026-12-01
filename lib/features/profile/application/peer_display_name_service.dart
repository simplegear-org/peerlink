// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'peer_display_name_api.dart';
import '../domain/peer_display_name.dart';
export 'peer_display_name_api.dart';

/// The only policy for a user's display label. Group titles and explicit
/// identity fields are not user names and stay with their existing owners.
class PeerDisplayNameService implements PeerDisplayNameApi {
  PeerDisplayNameService({
    required String? Function(String peerId) contactNameFor,
    required String? Function(String peerId) profileNameFor,
    Iterable<String> Function()? knownPeerIds,
  }) : _contactNameFor = contactNameFor,
       _profileNameFor = profileNameFor,
       _knownPeerIds = knownPeerIds ?? _emptyPeers;

  final String? Function(String peerId) _contactNameFor;
  final String? Function(String peerId) _profileNameFor;
  final Iterable<String> Function() _knownPeerIds;
  final List<StreamSubscription<String>> _subscriptions = [];
  StreamController<String>? _updates;

  static Iterable<String> _emptyPeers() => const [];

  @override
  Iterable<String> get knownPeerIds => _knownPeerIds();

  @override
  Stream<String> get updatesStream =>
      (_updates ??= StreamController<String>.broadcast()).stream;

  void bindUpdates(Iterable<Stream<String>> sources) {
    if (_subscriptions.isNotEmpty) {
      throw StateError('Name updates already bound');
    }
    for (final source in sources) {
      _subscriptions.add(source.listen((peerId) => _updates?.add(peerId)));
    }
  }

  Future<void> dispose() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await _updates?.close();
  }

  @override
  String displayNameFor(
    String? peerId, {
    bool compact = true,
    String? profileNameHint,
  }) {
    final id = peerId?.trim() ?? '';
    final contact = id.isEmpty ? '' : _contactNameFor(id)?.trim() ?? '';
    if (contact.isNotEmpty && contact != id) return contact;
    final profile = id.isEmpty ? '' : _profileNameFor(id)?.trim() ?? '';
    return resolve(
      peerId: id,
      contactName: contact,
      profileName: profile.isEmpty ? profileNameHint : profile,
      compact: compact,
    );
  }

  static String resolve({
    required String peerId,
    String? contactName,
    String? profileName,
    bool compact = true,
  }) {
    return PeerDisplayName.resolve(
      peerId: peerId,
      contactName: contactName,
      profileName: profileName,
      compact: compact,
    );
  }

  static String shortPeerId(String peerId) {
    return PeerDisplayName.shortPeerId(peerId);
  }
}
