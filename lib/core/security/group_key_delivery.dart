// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'package:crypto/crypto.dart';

String groupKeyFingerprint(String encoded) =>
    sha256.convert(base64Decode(encoded)).toString();

typedef KeyDelivery = ({
  String groupId,
  int version,
  String fingerprint,
  String peer,
  bool ack,
});

typedef KeyDeliveryProgress = ({int version, int members, int? confirmed});

typedef GroupKeyAuthority = ({
  String owner,
  Set<String> members,
  Set<String> admins,
  int revision,
});

enum KeyAckResult { confirmed, deferred, rejected }

typedef ConfirmedGroupMembership = ({
  String groupId,
  String actor,
  Set<String> before,
  Set<String> members,
  bool adding,
  List<String> changed,
  int? version,
});

/// Only an admitted SQLCipher store can provide delivery evidence.
abstract interface class GroupKeyDeliveryProvider {
  GroupKeyDeliveryStore? get deliveryStore;
}

abstract interface class GroupKeyDeliveryStore {
  Future<List<String>?> epochMembers(
    String groupId,
    int version,
    String issuer,
  );
  Future<void> expectRoster(
    String groupId,
    Set<String> members, {
    String? rotateBy,
    Set<String>? previousMembers,
    int? membershipVersion,
  });
  Future<void> recordConfirmedMembership(ConfirmedGroupMembership change);
  Future<List<ConfirmedGroupMembership>> pendingMemberships(String actor);
  Future<void> finishMembership(ConfirmedGroupMembership change, int version);
  Future<void> blockPublication(String groupId, {Set<String>? previousMembers});
  Future<bool> admits(String groupId, int? version, Set<String> members);
  Future<bool> hasEpoch(String groupId, int version);
  Future<void> commitRotation(
    String groupId,
    int? previousVersion,
    String? previousKey,
    int version,
    String key,
    String issuer,
    Set<String> members, {
    bool requirePending = false,
    GroupKeyAuthority? authority,
    bool creating = false,
  });
  Future<String?> authorizedKey(String groupId, int version, String recipient);
  Future<void> verifyAndOweAck(
    KeyDelivery item,
    String encoded, {
    List<String>? issuedMembers,
    String? localPeer,
    bool localModerator = false,
    Set<String>? observedMembers,
    Set<String> otherModerators = const {},
  });
  Future<void> oweCurrentAcks(
    String groupId,
    String localPeer,
    Set<String> members,
    Set<String> moderators,
  );
  Future<bool> confirm(KeyDelivery item);
  Future<KeyAckResult> recordAck(
    KeyDelivery item, {
    required bool activeMember,
  });
  Future<bool> owesAck(KeyDelivery item);
  Future<List<KeyDelivery>> due(
    int now, {
    int limit = 64,
    bool acksOnly = false,
  });
  Future<int?> nextAttempt();
  Future<int?> claim(KeyDelivery item, int now, {bool requested = false});
  Future<void> finish(KeyDelivery item, int claim, {required bool queued});
  Future<void> revoke(String groupId, Set<String> members);
  Future<KeyDeliveryProgress> progress(String groupId, Set<String> members);
}
