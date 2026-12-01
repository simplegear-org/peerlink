// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../runtime/structured_diagnostic.dart';

/// Requests a bounded relay replay before an inbound envelope is acknowledged.
class ReliableDeliveryDeferredException
    implements Exception, DiagnosticFailure {
  final String reason;
  final bool acknowledgeImmediately;
  @override
  final DiagnosticReason diagnosticReason;

  const ReliableDeliveryDeferredException(
    this.reason, {
    this.acknowledgeImmediately = false,
    this.diagnosticReason = DiagnosticReason.deferred,
  });

  @override
  String toString() => 'ReliableDeliveryDeferredException($reason)';
}
