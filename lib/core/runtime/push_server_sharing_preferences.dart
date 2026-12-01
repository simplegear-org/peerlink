// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'storage_service.dart';

class PushServerSharingPreferences {
  static const String shareOutgoingServersKey =
      'push_server_sharing.share_outgoing_servers';
  static const String receiveIncomingServersKey =
      'push_server_sharing.receive_incoming_servers';

  const PushServerSharingPreferences._();

  static bool shareOutgoingServers(ApplicationStateBox settings) {
    return settings.get(shareOutgoingServersKey) != false;
  }

  static bool receiveIncomingServers(ApplicationStateBox settings) {
    return shareOutgoingServers(settings) &&
        settings.get(receiveIncomingServersKey) != false;
  }

  static Future<void> setShareOutgoingServers(
    ApplicationStateBox settings,
    bool value,
  ) async {
    await settings.put(shareOutgoingServersKey, value);
    if (!value) {
      await settings.put(receiveIncomingServersKey, false);
    }
  }

  static Future<void> setReceiveIncomingServers(
    ApplicationStateBox settings,
    bool value,
  ) async {
    if (!shareOutgoingServers(settings)) {
      await settings.put(receiveIncomingServersKey, false);
      return;
    }
    await settings.put(receiveIncomingServersKey, value);
  }
}
