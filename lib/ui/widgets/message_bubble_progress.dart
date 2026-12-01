// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/material.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';

import '../localization/app_strings.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import '../theme/app_theme.dart';

class MessageFileProgress extends StatelessWidget {
  final Message message;

  const MessageFileProgress({super.key, required this.message});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = (message.transferProgress ?? 0).clamp(0.0, 1.0);
    final percent = (value * 100).round();
    final strings = context.strings;
    final isError = RelayTransferStatus.isFailure(message.transferStatus);
    if (RelayTransferStatus.normalize(message.transferStatus) ==
        RelayTransferStatus.incomingDeferred) {
      return Text(
        strings.translateTransferStatus(RelayTransferStatus.incomingDeferred),
        style: theme.textTheme.bodySmall?.copyWith(color: AppTheme.muted),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: isError ? 0 : (value == 0 ? null : value),
            minHeight: 6,
            backgroundColor: AppTheme.paper,
            valueColor: AlwaysStoppedAnimation<Color>(
              isError ? Colors.red.shade400 : AppTheme.accent,
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '${strings.translateTransferStatus(message.transferStatus)}${value > 0 ? " $percent%" : ""}',
          style: theme.textTheme.bodySmall?.copyWith(color: AppTheme.muted),
        ),
      ],
    );
  }
}
