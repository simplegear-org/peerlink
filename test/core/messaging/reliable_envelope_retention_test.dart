// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/reliable_envelope_retention.dart';

void main() {
  test('encrypted key controls request thirty days', () {
    for (final kind in ['groupKey', 'groupKeyAck']) {
      expect(reliableEncryptedDirectTtlSeconds({'kind': kind}), 2592000);
    }
  });

  test('ordinary and unknown controls retain one day', () {
    for (final kind in [
      'text',
      'media',
      'groupKeyRequest',
      'groupMembers',
      'groupKeyRotateRequest',
      'callControl',
      'unknown',
      null,
      12,
    ]) {
      expect(reliableEncryptedDirectTtlSeconds({'kind': kind}), 86400);
    }
    expect(reliableEncryptedDirectTtlSeconds({}), 86400);
  });
}
