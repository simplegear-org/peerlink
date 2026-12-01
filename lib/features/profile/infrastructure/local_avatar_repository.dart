// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/foundation.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/profile/infrastructure/local_avatar_cache.dart';

/// Read-only local avatar port. Remote recovery belongs to AvatarService after
/// runtime binding; cached paths are available during offline startup.
class LocalAvatarRepository extends ChangeNotifier {
  LocalAvatarRepository({required StorageService storage})
    : _cache = LocalAvatarCache(storage: storage);

  final LocalAvatarCache _cache;

  String? pathForPeer(String peerId) {
    return _cache.validPathForPeer(peerId);
  }

  /// Restores missing managed files after the first local frame. No widget
  /// build performs decoding or I/O; completion notifies avatar consumers.
  Future<void> restoreMissingCachedAvatars() async {
    var changed = false;
    for (final peerId in _cache.peerIds) {
      if (_cache.validPathForPeer(peerId) != null) continue;
      if (await _cache.restorePathForPeer(peerId) != null) changed = true;
    }
    if (changed) notifyListeners();
  }
}
