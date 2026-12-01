// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';
import 'dart:typed_data';

import '../runtime/structured_diagnostic.dart';

class RelayBlobNotFoundException implements Exception {
  final String blobId;
  final String details;

  RelayBlobNotFoundException(this.blobId, {this.details = 'blob not found'});

  @override
  String toString() =>
      'RelayBlobNotFoundException(blobId=$blobId, details=$details)';
}

class RelayUnavailableException implements Exception, DiagnosticFailure {
  @override
  DiagnosticReason get diagnosticReason => DiagnosticReason.relayUnavailable;
  static const String notConfigured = 'no message relay servers configured';
  static const String unavailable = 'message relay servers unavailable';

  final String details;

  RelayUnavailableException({this.details = notConfigured});

  bool get isNotConfigured => details == notConfigured;

  bool get isUnavailable => details == unavailable;

  @override
  String toString() => 'RelayUnavailableException(details=$details)';
}

class RelayEnvelope {
  final String id;
  final String from;
  final String to;
  final String? groupId;
  final List<String>? recipients;
  final int timestampMs;
  final int ttlSeconds;
  final Uint8List payload;
  final Uint8List signature;
  final Uint8List senderSigningPublicKey;

  RelayEnvelope({
    required this.id,
    required this.from,
    required this.to,
    this.groupId,
    this.recipients,
    required this.timestampMs,
    required this.ttlSeconds,
    required this.payload,
    required this.signature,
    required this.senderSigningPublicKey,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'from': from,
    'to': to,
    'ts': timestampMs,
    'ttl': ttlSeconds,
    'payload': base64Encode(payload),
    'sig': base64Encode(signature),
    'signingPub': base64Encode(senderSigningPublicKey),
  };

  factory RelayEnvelope.fromJson(Map<String, dynamic> json) {
    return RelayEnvelope(
      id: json['id'] as String,
      from: json['from'] as String,
      to: json['to'] as String,
      groupId: json['groupId'] as String?,
      recipients: json['recipients'] is List
          ? (json['recipients'] as List).whereType<String>().toList(
              growable: false,
            )
          : null,
      timestampMs: json['ts'] as int,
      ttlSeconds: json['ttl'] as int,
      payload: base64Decode(json['payload'] as String),
      signature: base64Decode(json['sig'] as String),
      senderSigningPublicKey: base64Decode(json['signingPub'] as String),
    );
  }
}

class RelayGroupEnvelope {
  final String id;
  final String from;
  final String groupId;
  final List<String> recipientIds;
  final int timestampMs;
  final int ttlSeconds;
  final Uint8List payload;
  final Uint8List signature;
  final Uint8List senderSigningPublicKey;

  RelayGroupEnvelope({
    required this.id,
    required this.from,
    required this.groupId,
    required this.recipientIds,
    required this.timestampMs,
    required this.ttlSeconds,
    required this.payload,
    required this.signature,
    required this.senderSigningPublicKey,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'from': from,
    'groupId': groupId,
    'recipients': recipientIds,
    'ts': timestampMs,
    'ttl': ttlSeconds,
    'payload': base64Encode(payload),
    'sig': base64Encode(signature),
    'signingPub': base64Encode(senderSigningPublicKey),
  };
}

class RelayAck {
  final String id;
  final String from;
  final String to;
  final int timestampMs;
  final Uint8List signature;
  final Uint8List senderSigningPublicKey;

  RelayAck({
    required this.id,
    required this.from,
    required this.to,
    required this.timestampMs,
    required this.signature,
    required this.senderSigningPublicKey,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'from': from,
    'to': to,
    'ts': timestampMs,
    'sig': base64Encode(signature),
    'signingPub': base64Encode(senderSigningPublicKey),
  };
}

class RelayFetchResult {
  final List<RelayFetchedEnvelope> fetchedMessages;
  final String? cursor;
  final bool hadSuccessfulServer;
  final bool allServersUnavailable;

  RelayFetchResult({
    List<RelayEnvelope> messages = const <RelayEnvelope>[],
    List<RelayFetchedEnvelope>? fetchedMessages,
    required this.cursor,
    this.hadSuccessfulServer = false,
    this.allServersUnavailable = false,
  }) : fetchedMessages =
           fetchedMessages ??
           messages
               .map((envelope) => RelayFetchedEnvelope(envelope: envelope))
               .toList(growable: false);

  List<RelayEnvelope> get messages => fetchedMessages
      .map((fetchedEnvelope) => fetchedEnvelope.envelope)
      .toList(growable: false);
}

class RelayFetchedEnvelope {
  final RelayEnvelope envelope;
  final List<String> relayServers;

  RelayFetchedEnvelope({
    required this.envelope,
    List<String> relayServers = const <String>[],
  }) : relayServers = relayServers.toSet().toList(growable: false)..sort();
}

class RelayWriteReceipt {
  const RelayWriteReceipt({
    required this.objectId,
    required this.attemptedRelayIds,
    required this.successfulRelayIds,
    required this.failedRelayReasons,
    required this.requiredSuccessCount,
    required this.quorumSatisfied,
    required this.completedAt,
  });

  final String objectId;
  final List<String> attemptedRelayIds;
  final List<String> successfulRelayIds;
  final Map<String, String> failedRelayReasons;
  final int requiredSuccessCount;
  final bool quorumSatisfied;
  final DateTime completedAt;

  /// Compatibility alias. Downstream hints must use only successful replicas.
  List<String> get serverUrls => successfulRelayIds;

  static final empty = RelayWriteReceipt(
    objectId: '',
    attemptedRelayIds: const <String>[],
    successfulRelayIds: const <String>[],
    failedRelayReasons: const <String, String>{},
    requiredSuccessCount: 1,
    quorumSatisfied: false,
    completedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );

  bool get isEmpty => successfulRelayIds.isEmpty;
}

class RelayWriteException implements Exception, DiagnosticFailure {
  @override
  DiagnosticReason get diagnosticReason => DiagnosticReason.quorumNotReached;
  const RelayWriteException(this.receipt);

  final RelayWriteReceipt receipt;

  @override
  String toString() =>
      'RelayWriteException(objectId=${receipt.objectId}, '
      'success=${receipt.successfulRelayIds.length}/${receipt.requiredSuccessCount})';
}

/// The relay no longer recognizes the exact owner-signed administrator token.
class RelayAdminDelegationRejected extends RelayWriteException {
  const RelayAdminDelegationRejected(super.receipt);
  @override
  DiagnosticReason get diagnosticReason =>
      DiagnosticReason.groupAdminDelegationRejected;
}

/// A quorum explicitly rejected the signed group sender or recipient set.
class RelayGroupMembershipRejected extends RelayWriteException {
  const RelayGroupMembershipRejected.sender(super.receipt)
    : diagnosticReason = DiagnosticReason.groupSenderNotMember;
  const RelayGroupMembershipRejected.recipient(super.receipt)
    : diagnosticReason = DiagnosticReason.groupRecipientNotMember;
  @override
  final DiagnosticReason diagnosticReason;
}

class RelayAckReceipt {
  const RelayAckReceipt({
    required this.successfulServerUrls,
    required this.failedServerUrls,
  });

  final List<String> successfulServerUrls;
  final List<String> failedServerUrls;

  bool get isComplete => failedServerUrls.isEmpty;
}

class RelayBlobStoreReceipt {
  const RelayBlobStoreReceipt({
    required this.blobId,
    required this.relayServers,
  });

  final String blobId;
  final List<String> relayServers;
}

class RelayBlobUploadEnvelope {
  final String id;
  final String from;
  final String groupId;
  final String fileName;
  final String? mimeType;
  final int timestampMs;
  final int ttlSeconds;
  final Uint8List payload;
  final Uint8List signature;
  final Uint8List senderSigningPublicKey;

  RelayBlobUploadEnvelope({
    required this.id,
    required this.from,
    required this.groupId,
    required this.fileName,
    required this.mimeType,
    required this.timestampMs,
    required this.ttlSeconds,
    required this.payload,
    required this.signature,
    required this.senderSigningPublicKey,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'from': from,
    'groupId': groupId,
    'fileName': fileName,
    'mimeType': mimeType,
    'ts': timestampMs,
    'ttl': ttlSeconds,
    'payload': base64Encode(payload),
    'sig': base64Encode(signature),
    'signingPub': base64Encode(senderSigningPublicKey),
  };
}

class RelayBlobDownload {
  final String id;
  final String fileName;
  final String? mimeType;
  final int sizeBytes;
  final Uint8List payload;
  final bool isNotFound;

  RelayBlobDownload({
    required this.id,
    required this.fileName,
    required this.mimeType,
    required this.sizeBytes,
    required this.payload,
    this.isNotFound = false,
  });

  factory RelayBlobDownload.notFound(String blobId) {
    return RelayBlobDownload(
      id: blobId,
      fileName: '',
      mimeType: null,
      sizeBytes: 0,
      payload: Uint8List(0),
      isNotFound: true,
    );
  }
}

class RelayGroupMembersUpdateEnvelope {
  final String id;
  final String from;
  final String groupId;
  final String ownerPeerId;
  final List<String> memberPeerIds;
  final int timestampMs;
  final int ttlSeconds;
  final Uint8List signature;
  final Uint8List senderSigningPublicKey;
  final String? memberAction;
  final List<String> changedPeerIds;
  final int? delegationVersion;
  final Map<String, dynamic>? adminDelegation;
  final List<Map<String, dynamic>> adminDelegations;

  RelayGroupMembersUpdateEnvelope({
    required this.id,
    required this.from,
    required this.groupId,
    required this.ownerPeerId,
    required this.memberPeerIds,
    required this.timestampMs,
    required this.ttlSeconds,
    required this.signature,
    required this.senderSigningPublicKey,
    this.memberAction,
    this.changedPeerIds = const <String>[],
    this.delegationVersion,
    this.adminDelegation,
    this.adminDelegations = const <Map<String, dynamic>>[],
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'from': from,
    'groupId': groupId,
    'ownerPeerId': ownerPeerId,
    'memberPeerIds': memberPeerIds,
    'ts': timestampMs,
    'ttl': ttlSeconds,
    'sig': base64Encode(signature),
    'signingPub': base64Encode(senderSigningPublicKey),
    if (memberAction != null) 'memberAction': memberAction,
    if (changedPeerIds.isNotEmpty) 'changedPeerIds': changedPeerIds,
    if (delegationVersion != null) 'delegationVersion': delegationVersion,
    if (adminDelegation != null) 'adminDelegation': adminDelegation,
    if (delegationVersion != null) 'adminDelegations': adminDelegations,
  };
}
