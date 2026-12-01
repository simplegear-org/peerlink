// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/app/runtime/late_bound_node_ports.dart';
import 'app_ui_dependencies.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_repository.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/profile/infrastructure/local_avatar_repository.dart';
import 'package:peerlink/features/profile/infrastructure/stored_peer_display_names.dart';

/// Local-only presentation inputs.  This graph deliberately has no runtime
/// capability: it is safe to compose before identity, relay, TURN or node.
class AppLocalDependencies {
  AppLocalDependencies({
    required this.storage,
    required IdentityService localIdentity,
  }) : contacts = ContactsRepository(
         storage: storage,
         displayNames: StoredPeerDisplayNames.create(storage),
       ),
       callLogs = CallLogRepository(storage: storage),
       chatSummaries = const ChatDatabaseSummaryStore(),
       chatMessages = const ChatDatabaseChatMessageStore(),
       avatars = LocalAvatarRepository(storage: storage),
       identity = LateBoundIdentityPort(localIdentity) {
    ui = AppUiDependencies.create(
      identity: identity,
      network: network,
      messaging: messaging,
      calls: calls,
      moderation: moderation,
      events: events,
      storage: storage,
    );
    ui.settingsController.serverHealth.restoreLocalConfiguration();
  }

  final LateBoundIdentityPort identity;
  final network = LateBoundNetworkPort();
  final messaging = LateBoundMessagingPort();
  final calls = LateBoundCallsPort();
  final moderation = LateBoundModerationPort();
  final events = LateBoundEventsPort();
  late final AppUiDependencies ui;

  Future<void> dispose() async {
    await events.dispose();
    await ui.settingsController.serverHealth.dispose();
    await ui.dispose();
    await network.dispose();
    identity.detach();
    messaging.detach();
    await calls.dispose();
    moderation.detach();
  }

  final StorageService storage;
  final ContactsRepository contacts;
  final CallLogRepository callLogs;
  final ChatSummaryStore chatSummaries;
  final ChatMessageStore chatMessages;
  final LocalAvatarRepository avatars;
}
