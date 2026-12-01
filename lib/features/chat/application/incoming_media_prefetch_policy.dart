// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/features/chat/domain/message.dart';

/// Automatically fetch supported incoming media with a known bounded size.
/// Relay currently materializes the blob in memory, so unknown or oversized
/// payloads must remain deferred until a streaming download path exists.
class IncomingMediaPrefetchPolicy {
  static const int maxBackgroundMediaBytes = 32 * 1024 * 1024;

  const IncomingMediaPrefetchPolicy();

  bool allows(Message message) {
    final size = message.fileSizeBytes;
    if (size == null || size < 0 || size > maxBackgroundMediaBytes) {
      return false;
    }
    final mimeType = (message.mimeType ?? '').trim().toLowerCase();
    return mimeType.startsWith('image/') ||
        mimeType.startsWith('audio/') ||
        mimeType.startsWith('video/');
  }
}
