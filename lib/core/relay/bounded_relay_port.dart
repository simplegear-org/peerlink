// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import '../messaging/inbound_execution.dart';
import 'relay_models.dart';

/// Optional capability: legacy/unbounded transports fail closed for this API.
abstract interface class BoundedRelayPort {
  Future<RelayFetchResult> fetchBounded(
    String recipientId,
    InboundExecution execution, {
    String? cursor,
    List<String>? relayServers,
    String? priorityEnvelopeId,
  });
  Future<RelayAckReceipt> ackBounded(
    RelayAck ack,
    InboundExecution execution, {
    required List<String> relayServers,
  });
}
