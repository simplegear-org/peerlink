// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:flutter/material.dart';

import '../../features/profile/application/avatar_service.dart';
import '../localization/app_strings.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import '../theme/app_theme.dart';
import '../widgets/peer_avatar.dart';
import 'chat_screen_actions.dart';

class ChatScreenAppBar extends StatelessWidget implements PreferredSizeWidget {
  final Chat chat;
  final String displayName;
  final AvatarService avatarService;
  final bool isGroupChat;
  final bool isGroupOwner;
  final bool canManageParticipants;
  final bool canAddChatContact;
  final bool isBlocked;
  final String subtitle;
  final VoidCallback? onProfilePressed;
  final VoidCallback? onCallPressed;
  final Future<void> Function(String peerId) onAddContactPressed;
  final Future<void> Function() onAddParticipantsPressed;
  final Future<void> Function() onAdministratorsPressed;
  final Future<void> Function() onRemoveParticipantsPressed;
  final Future<void> Function() onRenameGroupPressed;
  final Future<void> Function() onSetAvatarPressed;
  final Future<void> Function() onBlockUserPressed;
  final Future<void> Function() onUnblockUserPressed;
  final Future<void> Function() onReportUserPressed;
  final Future<void> Function() onDeleteChatPressed;

  const ChatScreenAppBar({
    super.key,
    required this.chat,
    required this.displayName,
    required this.avatarService,
    required this.isGroupChat,
    required this.isGroupOwner,
    required this.canManageParticipants,
    required this.canAddChatContact,
    required this.isBlocked,
    required this.subtitle,
    required this.onProfilePressed,
    required this.onCallPressed,
    required this.onAddContactPressed,
    required this.onAddParticipantsPressed,
    required this.onAdministratorsPressed,
    required this.onRemoveParticipantsPressed,
    required this.onRenameGroupPressed,
    required this.onSetAvatarPressed,
    required this.onBlockUserPressed,
    required this.onUnblockUserPressed,
    required this.onReportUserPressed,
    required this.onDeleteChatPressed,
  });

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = context.strings;
    return AppBar(
      titleSpacing: 20,
      title: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onProfilePressed,
        child: Row(
          children: [
            PeerAvatar(
              peerId: chat.peerId,
              displayName: displayName,
              avatarService: avatarService,
              imagePath: isGroupChat ? chat.avatarPath : null,
              size: 34,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(displayName),
                  Text(
                    subtitle,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: AppTheme.muted,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (!isGroupChat && onCallPressed != null)
          IconButton(
            icon: const Icon(Icons.call_rounded),
            onPressed: onCallPressed,
          ),
        PopupMenuButton<ChatMenuAction>(
          onSelected: (action) {
            switch (action) {
              case ChatMenuAction.addContact:
                unawaited(onAddContactPressed(chat.peerId));
                break;
              case ChatMenuAction.addParticipants:
                unawaited(onAddParticipantsPressed());
                break;
              case ChatMenuAction.administrators:
                unawaited(onAdministratorsPressed());
                break;
              case ChatMenuAction.removeParticipants:
                unawaited(onRemoveParticipantsPressed());
                break;
              case ChatMenuAction.renameGroup:
                unawaited(onRenameGroupPressed());
                break;
              case ChatMenuAction.setAvatar:
                unawaited(onSetAvatarPressed());
                break;
              case ChatMenuAction.blockUser:
                unawaited(onBlockUserPressed());
                break;
              case ChatMenuAction.unblockUser:
                unawaited(onUnblockUserPressed());
                break;
              case ChatMenuAction.reportUser:
                unawaited(onReportUserPressed());
                break;
              case ChatMenuAction.deleteChat:
                unawaited(onDeleteChatPressed());
                break;
            }
          },
          itemBuilder: (context) => [
            if (canAddChatContact)
              PopupMenuItem(
                value: ChatMenuAction.addContact,
                child: Text(strings.addContact),
              ),
            if (isGroupOwner)
              PopupMenuItem(
                value: ChatMenuAction.administrators,
                child: Text(strings.administrators),
              ),
            if (canManageParticipants)
              PopupMenuItem(
                value: ChatMenuAction.addParticipants,
                child: Text(strings.addParticipants),
              ),
            if (canManageParticipants)
              PopupMenuItem(
                value: ChatMenuAction.removeParticipants,
                child: Text(strings.removeParticipants),
              ),
            if (isGroupOwner)
              PopupMenuItem(
                value: ChatMenuAction.renameGroup,
                child: Text(strings.renameChat),
              ),
            if (isGroupOwner)
              PopupMenuItem(
                value: ChatMenuAction.setAvatar,
                child: Text(strings.addAvatar),
              ),
            if (!isGroupChat && !isBlocked)
              PopupMenuItem(
                value: ChatMenuAction.blockUser,
                child: Text(strings.blockUser),
              ),
            if (!isGroupChat && isBlocked)
              PopupMenuItem(
                value: ChatMenuAction.unblockUser,
                child: Text(strings.unblockUser),
              ),
            if (!isGroupChat)
              PopupMenuItem(
                value: ChatMenuAction.reportUser,
                child: Text(strings.report),
              ),
            PopupMenuItem(
              value: ChatMenuAction.deleteChat,
              child: Text(strings.deleteDialog),
            ),
          ],
        ),
      ],
    );
  }
}
