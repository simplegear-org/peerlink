// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/network_event_bus.dart';
import 'package:peerlink/features/chat/application/chat_inbound_application_service.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';

/// Binds the common inbound service to foreground reliable-message events.
class ChatInboundSubscriptionCoordinator {
  ChatInboundSubscriptionCoordinator({
    required this.facade,
    required this.applicationService,
    required this.waitUntilReady,
  });

  final ChatRuntimeApi facade;
  final ChatInboundApplicationService applicationService;
  final Future<void> Function() waitUntilReady;
  NetworkEventHandlerRegistration? _registration;

  void start() {
    _registration ??= facade.addMessageEventHandler((event) async {
      await waitUntilReady();
      await applicationService.handle(event.payload);
    });
  }

  Future<void> dispose() async {
    await _registration?.cancel();
    _registration = null;
  }
}
