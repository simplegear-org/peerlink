// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'reliable_envelope_retention.dart';

class ReliableOperationId {
  const ReliableOperationId._();

  /// A local outbox identity. The Reliable wire envelope gets a random ID
  /// each time a new operation is sealed.
  static String? keyControlMessage({
    required String kind,
    required String text,
  }) {
    final scope = keyControlScope(kind: kind, text: text);
    if (scope == null) return null;
    final encoded = jsonEncode([kind, scope.groupId, scope.version]);
    return 'key-control:${sha256.convert(utf8.encode(encoded))}';
  }

  static ({String groupId, int version, bool wakesAfterQuorum})?
  keyControlScope({required String kind, required String text}) {
    if (!isGroupKeyDeliveryControl(kind)) return null;
    final prefix = kind == 'groupKey'
        ? '__peerlink_group_key_v1__:'
        : '__peerlink_group_key_ack_v1__:';
    if (!text.startsWith(prefix)) return null;
    final decoded = jsonDecode(text.substring(prefix.length));
    if (decoded is! Map ||
        decoded['groupId'] is! String ||
        decoded['keyVersion'] is! int) {
      return null;
    }
    return (
      groupId: decoded['groupId'] as String,
      version: decoded['keyVersion'] as int,
      wakesAfterQuorum: kind == 'groupKeyAck' || decoded['requestAck'] == true,
    );
  }

  static String pendingMessage({
    required bool isGroup,
    required String targetId,
    String? messageId,
  }) {
    final prefix = isGroup ? 'group' : 'direct';
    final effectiveMessageId =
        messageId ?? DateTime.now().microsecondsSinceEpoch.toString();
    return '$prefix:$targetId:$effectiveMessageId';
  }
}
