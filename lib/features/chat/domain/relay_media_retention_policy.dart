// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'message.dart';

/// Client download window, independent from permanent local media ownership.
class RelayMediaRetentionPolicy {
  const RelayMediaRetentionPolicy();
  static const maxDownloadAge = Duration(hours: 24);

  bool hasExpired(Message message, {required DateTime now}) {
    if (message.kind != MessageKind.file) return false;
    final receivedAt = message.incoming ? message.mediaReceivedAt : null;
    // Legacy rows have no local receipt time. Conservatively use the existing
    // message timestamp without resetting the window on read/restart.
    return now.difference(receivedAt ?? message.timestamp) >= maxDownloadAge;
  }
}
