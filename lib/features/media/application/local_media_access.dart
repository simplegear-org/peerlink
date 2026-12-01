// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

/// On-demand plaintext access. Persistence and temporary lifetime have one owner.
abstract interface class LocalMediaAccess {
  /// Compatibility access: plaintext may remain until the bounded cache TTL.
  Future<String?> openMedia(String? path);

  /// Scoped consumers pin shared plaintext; the last release retires the copy
  /// after authenticated canonical validation. Failed cleanup remains retryable.
  Future<LocalMediaLease?> acquireMedia(String? path);
}

class LocalMediaLease {
  LocalMediaLease(this.path, this._release);
  final String path;
  final Future<void> Function() _release;
  bool _released = false;
  Future<void>? _releasing;
  Future<void> release() async {
    if (_released) return;
    final current = _releasing;
    if (current != null) return current;
    final operation = _release();
    _releasing = operation;
    try {
      await operation;
      _released = true;
    } finally {
      _releasing = null;
    }
  }
}

/// Writable plaintext is always created inside the active canonical media
/// runtime. UI code must never independently choose a system-temp path.
abstract interface class ManagedMediaTemporaryAccess {
  Future<LocalMediaLease> createWritableMedia({required String extension});
}

/// Share-sheet completion is not a receiving application's read-completion ACK.
/// Release uses the existing compatibility TTL, rather than immediate unlink.
/// This bounded grace period is not a guarantee for arbitrary external readers.
abstract interface class SharedMediaAccess {
  Future<LocalMediaLease?> acquireSharedMedia(String? path);
}
