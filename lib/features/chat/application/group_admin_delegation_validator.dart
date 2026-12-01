// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Validates the owner-signed capability before it is persisted or used.
class GroupAdminDelegationValidator {
  const GroupAdminDelegationValidator._();

  static Future<bool> isUsable(
    Map<String, dynamic>? token, {
    required String groupId,
    required String adminPeerId,
    required int delegationVersion,
    Set<String> requiredPermissions = const {'members:add', 'members:remove'},
  }) async {
    if (token == null) return false;
    final permissions = token['permissions'];
    final protected = token['protectedPeerIds'];
    final expiresAtMs = token['expiresAtMs'];
    final signingPub = token['ownerSigningPub'];
    final signature = token['ownerSig'];
    if (token['version'] != 1 ||
        token['groupId'] != groupId ||
        token['adminPeerId'] != adminPeerId ||
        token['delegationVersion'] != delegationVersion ||
        expiresAtMs is! int ||
        expiresAtMs <= DateTime.now().millisecondsSinceEpoch ||
        signingPub is! String ||
        signingPub.isEmpty ||
        signature is! String ||
        signature.isEmpty ||
        permissions is! List ||
        permissions.any((item) => item is! String) ||
        !requiredPermissions.every(permissions.contains) ||
        protected is! List ||
        protected.any((item) => item is! String)) {
      return false;
    }
    final sortedPermissions = permissions.toList()..sort();
    final sortedProtected = List<String>.from(protected)..sort();
    final payload = utf8.encode(
      'v1|$groupId|$adminPeerId|${sortedPermissions.join(',')}|$expiresAtMs|$delegationVersion|${sortedProtected.join(',')}',
    );
    try {
      return await Ed25519().verify(
        payload,
        signature: Signature(
          base64Decode(signature),
          publicKey: SimplePublicKey(
            base64Decode(signingPub),
            type: KeyPairType.ed25519,
          ),
        ),
      );
    } catch (_) {
      return false;
    }
  }
}
