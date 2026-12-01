// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'message.dart';

class Chat {
  static bool isGroupLikePeerId(String peerId) => peerId.startsWith('group:');

  final String peerId;
  String name;
  bool isGroup;
  List<String> memberPeerIds;
  List<String> adminPeerIds;
  int delegationVersion;
  Map<String, Map<String, dynamic>> adminDelegations;
  String? ownerPeerId;
  String? avatarPath;
  int avatarUpdatedAtMs;
  int avatarRevision;
  int unreadCount;
  bool messagesLoaded;
  bool hasMoreMessages;
  Message? previewMessage;

  List<Message> messages = [];

  // A reply applies only to this running client's unchanged membership snapshot.
  // Invites and membership updates replace the list. Restarts discard the check.
  ({String nonce, List<String> members, DateTime expires})? membershipCheck;

  Chat({
    required this.peerId,
    required this.name,
    this.isGroup = false,
    List<String>? memberPeerIds,
    List<String>? adminPeerIds,
    this.delegationVersion = 0,
    Map<String, Map<String, dynamic>>? adminDelegations,
    this.ownerPeerId,
    this.avatarPath,
    this.avatarUpdatedAtMs = 0,
    this.avatarRevision = 0,
    this.unreadCount = 0,
    this.messagesLoaded = false,
    this.hasMoreMessages = true,
    this.previewMessage,
  }) : memberPeerIds = memberPeerIds ?? <String>[],
       adminPeerIds = adminPeerIds ?? <String>[],
       adminDelegations = adminDelegations ?? <String, Map<String, dynamic>>{};

  String get id => peerId;

  bool isOwner(String peerId) =>
      peerId.trim().isNotEmpty && peerId.trim() == ownerPeerId?.trim();

  bool isAdmin(String peerId) => adminPeerIds.contains(peerId.trim());

  bool canModerate(String peerId) => isOwner(peerId) || isAdmin(peerId);

  bool canManageParticipants(String actor) =>
      isGroup && memberPeerIds.contains(actor.trim()) && canModerate(actor);

  bool canRemoveParticipant(String actor, String target) =>
      canManageParticipants(actor) &&
      memberPeerIds.contains(target) &&
      target != actor.trim() &&
      !isOwner(target) &&
      (isOwner(actor) || !isAdmin(target));

  factory Chat.fromJson(Map<String, dynamic> json) {
    Message? preview;
    final rawPreview = json['lastMessage'];
    if (rawPreview is Map<String, dynamic>) {
      preview = Message.fromSummaryJson(Map<String, dynamic>.from(rawPreview));
    }

    final peerId = json['peerId'] as String;
    final isGroupFlag = json['isGroup'] as bool? ?? false;
    return Chat(
      peerId: peerId,
      name: json['name'] as String,
      isGroup: isGroupFlag || isGroupLikePeerId(peerId),
      memberPeerIds: (json['memberPeerIds'] as List? ?? const <dynamic>[])
          .whereType<String>()
          .toList(growable: false),
      adminPeerIds: (json['adminPeerIds'] as List? ?? const <dynamic>[])
          .whereType<String>()
          .toList(growable: false),
      delegationVersion: json['delegationVersion'] as int? ?? 0,
      adminDelegations: (json['adminDelegations'] is Map)
          ? (json['adminDelegations'] as Map).map(
              (key, value) => MapEntry(
                key.toString(),
                Map<String, dynamic>.from(value as Map),
              ),
            )
          : <String, Map<String, dynamic>>{},
      ownerPeerId: json['ownerPeerId'] as String?,
      avatarPath: json['avatarPath'] as String?,
      avatarUpdatedAtMs: json['avatarUpdatedAtMs'] as int? ?? 0,
      avatarRevision:
          json['avatarRevision'] as int? ??
          ((json['avatarPath'] as String?)?.trim().isNotEmpty == true ? 1 : 0),
      unreadCount: json['unreadCount'] as int? ?? 0,
      messagesLoaded: false,
      hasMoreMessages: json['hasMoreMessages'] as bool? ?? true,
      previewMessage: preview,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'peerId': peerId,
      'name': name,
      'isGroup': isGroup,
      'memberPeerIds': memberPeerIds,
      'adminPeerIds': adminPeerIds,
      'delegationVersion': delegationVersion,
      'adminDelegations': adminDelegations,
      'ownerPeerId': ownerPeerId,
      'avatarPath': avatarPath,
      'avatarUpdatedAtMs': avatarUpdatedAtMs,
      'avatarRevision': avatarRevision,
      'unreadCount': unreadCount,
      'messagesLoaded': messagesLoaded,
      'hasMoreMessages': hasMoreMessages,
      'lastMessage': lastMessage?.toSummaryJson(),
    };
  }

  Message? get lastMessage {
    if (messages.isEmpty) {
      return previewMessage;
    }
    final loaded = messages.last;
    final durable = previewMessage;
    // Headless NSE may advance the summary while Runner holds an older page.
    if (durable != null && durable.timestamp.isAfter(loaded.timestamp)) {
      return durable;
    }
    return loaded;
  }
}
