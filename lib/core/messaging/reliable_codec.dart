// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:typed_data';

enum ReliableEnvelopeType {
  plainMessage,
  secureMessage,
  handshakeInit,
  handshakeResponse,
}

ReliableEnvelopeType parseReliableEnvelopeType(String rawType) {
  return ReliableEnvelopeType.values.firstWhere(
    (value) => value.name == rawType,
    orElse: () {
      throw FormatException('Unknown reliable envelope type: $rawType');
    },
  );
}

Uint8List buildReliableSignaturePayload({
  required String envelopeId,
  required String from,
  required String to,
  required int timestampMs,
  required int ttlSeconds,
  required Uint8List payload,
}) {
  final header = '$envelopeId|$from|$to|$timestampMs|$ttlSeconds|';
  final headerBytes = utf8.encode(header);
  final bytes = Uint8List(headerBytes.length + payload.length);
  bytes.setRange(0, headerBytes.length, headerBytes);
  bytes.setRange(headerBytes.length, bytes.length, payload);
  return bytes;
}

Uint8List buildReliableAckSignaturePayload({
  required String id,
  required String from,
  required String to,
  required int timestampMs,
}) {
  final header = '$id|$from|$to|$timestampMs';
  return Uint8List.fromList(utf8.encode(header));
}

String buildDirectBlobScopeId(String selfId, String peerId) {
  final peers = <String>[selfId.trim(), peerId.trim()]..sort();
  return 'dm:${peers.join('|')}';
}

Uint8List buildReliableGroupSignaturePayload({
  required String envelopeId,
  required String from,
  required String groupId,
  required List<String> recipients,
  required int timestampMs,
  required int ttlSeconds,
  required Uint8List payload,
}) {
  final recipientsPart = recipients.join(',');
  final header =
      '$envelopeId|$from|$groupId|$recipientsPart|$timestampMs|$ttlSeconds|';
  final headerBytes = utf8.encode(header);
  final bytes = Uint8List(headerBytes.length + payload.length);
  bytes.setRange(0, headerBytes.length, headerBytes);
  bytes.setRange(headerBytes.length, bytes.length, payload);
  return bytes;
}

Uint8List buildReliableBlobSignaturePayload({
  required String id,
  required String from,
  required String groupId,
  required String fileName,
  required String? mimeType,
  required int timestampMs,
  required int ttlSeconds,
  required Uint8List payload,
}) {
  final normalizedMime = (mimeType ?? '').trim();
  final header =
      '$id|$from|$groupId|$fileName|$normalizedMime|$timestampMs|$ttlSeconds|';
  final headerBytes = utf8.encode(header);
  final bytes = Uint8List(headerBytes.length + payload.length);
  bytes.setRange(0, headerBytes.length, headerBytes);
  bytes.setRange(headerBytes.length, bytes.length, payload);
  return bytes;
}

Uint8List buildReliablePrekeyBundleSignaturePayload({
  required String peerId,
  required int timestampMs,
  required Uint8List signingPublicKey,
  required Uint8List agreementPublicKey,
}) {
  final header =
      '$peerId|$timestampMs|${base64Encode(signingPublicKey)}|${base64Encode(agreementPublicKey)}';
  return Uint8List.fromList(utf8.encode(header));
}

Uint8List buildReliableGroupMembersSignaturePayload({
  required String id,
  required String from,
  required String groupId,
  required String ownerPeerId,
  required List<String> memberPeerIds,
  required int timestampMs,
  required int ttlSeconds,
}) {
  final members = List<String>.from(memberPeerIds)..sort();
  final membersPart = members.join(',');
  final header =
      '$id|$from|$groupId|$ownerPeerId|$membersPart|$timestampMs|$ttlSeconds';
  return Uint8List.fromList(utf8.encode(header));
}

Uint8List buildReliableOwnerGroupMembersV3SignaturePayload({
  required String id,
  required String from,
  required String groupId,
  required String ownerPeerId,
  required List<String> memberPeerIds,
  required int timestampMs,
  required int ttlSeconds,
  required int delegationVersion,
}) {
  final members = List<String>.from(memberPeerIds)..sort();
  return Uint8List.fromList(
    utf8.encode(
      'v3|$id|$from|$groupId|$ownerPeerId|${members.join(',')}|$timestampMs|$ttlSeconds|$delegationVersion',
    ),
  );
}

Uint8List buildReliableGroupAdminDelegationPayload({
  required String groupId,
  required String adminPeerId,
  required List<String> permissions,
  required int expiresAtMs,
  required int delegationVersion,
  required List<String> protectedPeerIds,
}) {
  final rights = List<String>.from(permissions)..sort();
  final protected = List<String>.from(protectedPeerIds)..sort();
  return Uint8List.fromList(
    utf8.encode(
      'v1|$groupId|$adminPeerId|${rights.join(',')}|$expiresAtMs|$delegationVersion|${protected.join(',')}',
    ),
  );
}

Uint8List buildReliableDelegatedGroupMembersSignaturePayload({
  required String id,
  required String from,
  required String groupId,
  required String ownerPeerId,
  required List<String> memberPeerIds,
  required int timestampMs,
  required int ttlSeconds,
  required String memberAction,
  required List<String> changedPeerIds,
  required int delegationVersion,
  required int delegationExpiresAtMs,
  required String delegationSignature,
}) {
  final members = List<String>.from(memberPeerIds)..sort();
  final changed = List<String>.from(changedPeerIds)..sort();
  return Uint8List.fromList(
    utf8.encode(
      'v2|$id|$from|$groupId|$ownerPeerId|${members.join(',')}|$timestampMs|$ttlSeconds|$memberAction|${changed.join(',')}|$delegationVersion|$delegationExpiresAtMs|$delegationSignature',
    ),
  );
}
