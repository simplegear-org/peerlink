// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Rebuilds only the Chats navigation destination when the unread count moves.
class UnreadMessagesNavigationDestination extends StatelessWidget {
  const UnreadMessagesNavigationDestination({
    super.key,
    required this.unreadMessagesCount,
    required this.label,
    this.icon = Icons.chat,
  });

  final ValueListenable<int> unreadMessagesCount;
  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: unreadMessagesCount,
      child: Icon(icon),
      builder: (context, unreadCount, icon) {
        return NavigationDestination(
          icon: unreadCount > 0
              ? Badge(
                  label: Text(
                    unreadCount > 99 ? '99+' : unreadCount.toString(),
                  ),
                  child: icon!,
                )
              : icon!,
          label: label,
        );
      },
    );
  }
}
