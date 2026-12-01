// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

const int reliableDefaultTtlSeconds = 86400;
const int reliableGroupKeyTtlSeconds = 2592000;

bool isGroupKeyDeliveryControl(Object? kind) =>
    kind == 'groupKey' || kind == 'groupKeyAck';

bool requiresSecureKeyControl(Map<String, dynamic> payload) {
  final kind = payload['kind'];
  final text = payload['text'];
  return kind == 'groupKey' ||
      kind == 'groupKeyRequest' ||
      kind == 'groupKeyAck' ||
      text is String &&
          (text.startsWith('__peerlink_group_key_v1__:') ||
              text.startsWith('__peerlink_group_key_request_v1__:') ||
              text.startsWith('__peerlink_group_key_ack_v1__:'));
}

/// Select retention from the local direct payload before session encryption.
/// Relay sees only the signed TTL, never the encrypted control kind.
int reliableEncryptedDirectTtlSeconds(Map<String, dynamic> payload) {
  final kind = payload['kind'];
  return isGroupKeyDeliveryControl(kind)
      ? reliableGroupKeyTtlSeconds
      : reliableDefaultTtlSeconds;
}
