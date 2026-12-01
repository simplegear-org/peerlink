// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../../core/calls/call_log_entry.dart';
import '../../features/calls/infrastructure/call_log_repository.dart';

class CallsController {
  final CallLogRepository repository;

  CallsController({required this.repository});

  Future<List<CallLogEntry>> loadEntries() async {
    return repository.readAll();
  }

  Future<int> loadMissedCallsBadgeCount() =>
      repository.loadMissedCallsBadgeCount();

  Future<void> markMissedCallsSeenNow() => repository.markMissedCallsSeen();

  Future<void> deleteEntries(Iterable<CallLogEntry> entries) async {
    for (final entry in entries) {
      await repository.deleteById(entry.id);
    }
  }
}
