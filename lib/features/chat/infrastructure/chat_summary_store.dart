// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'chat_database.dart';

abstract class ChatSummaryStore {
  Future<List<Map<String, dynamic>>> loadAll();

  Future<Map<String, dynamic>?> get(String peerId);

  Future<void> save(String peerId, Map<String, dynamic> json);

  Future<void> delete(String peerId);

  Future<int> unreadMessagesCount();
}

/// Atomic, conservative repair; implementations without cross-store evidence
/// must leave the record untouched.
abstract interface class SelfDirectSummaryRepair {
  Future<bool> deleteEmptySelfDirectSummary(String localPeerId);
}

abstract interface class BoundedChatSummaryStore {
  Future<Map<String, dynamic>?> getBounded(String peerId, int maxBytes);
}

class ChatDatabaseSummaryStore
    implements
        ChatSummaryStore,
        SelfDirectSummaryRepair,
        BoundedChatSummaryStore {
  const ChatDatabaseSummaryStore();

  @override
  Future<Map<String, dynamic>?> getBounded(String peerId, int maxBytes) =>
      ChatDatabaseService.runWithRecovery(
        (database) => database.getBoundedChatSummary(peerId, maxBytes),
        operation: 'boundedChatSummary',
      );

  @override
  Future<bool> deleteEmptySelfDirectSummary(String localPeerId) =>
      ChatDatabaseService.runWithRecovery(
        (database) => database.deleteEmptySelfDirectSummary(localPeerId),
        operation: 'repairEmptySelfDirectSummary',
      );

  @override
  Future<List<Map<String, dynamic>>> loadAll() {
    return ChatDatabaseService.runWithRecovery(
      (database) => database.getAllChatSummariesAsJson(),
      operation: 'loadAllChatSummaries',
    );
  }

  @override
  Future<Map<String, dynamic>?> get(String peerId) {
    return ChatDatabaseService.runWithRecovery(
      (database) => database.getChatSummaryAsJson(peerId),
      operation: 'getChatSummary($peerId)',
    );
  }

  @override
  Future<void> save(String peerId, Map<String, dynamic> json) async {
    await ChatDatabaseService.runWithRecovery(
      (database) => database.upsertChatSummary(peerId, json),
      operation: 'saveChatSummaryMap($peerId)',
    );
  }

  @override
  Future<void> delete(String peerId) async {
    await ChatDatabaseService.runWithRecovery(
      (database) => database.deleteChatSummary(peerId),
      operation: 'deleteChatSummaryMap($peerId)',
    );
  }

  @override
  Future<int> unreadMessagesCount() async {
    return ChatDatabaseService.runWithRecovery(
      (database) => database.unreadMessagesCount(),
      operation: 'unreadMessagesCount',
    );
  }
}
