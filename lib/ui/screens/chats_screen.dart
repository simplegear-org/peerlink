// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import 'package:peerlink/features/chat/application/chat_list_read_model.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import '../localization/app_strings.dart';
import '../state/chat_controller.dart';
import '../../features/profile/application/avatar_service.dart';
import '../../features/profile/application/peer_profile_read_model.dart';
import '../../features/notifications/application/notification_mute_preferences.dart';
import '../state/presence_service.dart';
import '../widgets/compact_card_tile_styles.dart';
import '../widgets/chat_tile.dart';
import '../widgets/peer_display_name_builder.dart';
import '../widgets/peer_avatar.dart';
import 'chat_screen.dart';
import 'chats_screen_view.dart';
import '../performance/ui_performance_telemetry.dart';

class ChatsScreen extends StatefulWidget {
  final bool isVisible;
  final ChatController controller;
  final PresenceService presenceService;
  final AvatarService avatarService;
  final PeerProfileReadApi peerProfile;
  final NotificationMutePreferences? notificationMutes;
  final UiPerformanceTelemetry? performanceTelemetry;

  const ChatsScreen({
    super.key,
    this.isVisible = true,
    required this.controller,
    required this.presenceService,
    required this.avatarService,
    required this.peerProfile,
    this.notificationMutes,
    this.performanceTelemetry,
  });

  @override
  State<ChatsScreen> createState() => _ChatsScreenState();
}

class _ChatsScreenState extends State<ChatsScreen> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.strings.chats)),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showCreateChatTypeSheet,
        icon: const Icon(Icons.group_add_rounded),
        label: Text(context.strings.newChat),
      ),
      body: SafeArea(
        child: _VisibilityAwareValueListenableBuilder<List<String>>(
          isVisible: widget.isVisible,
          valueListenable: widget.controller.chatListReadModel.orderedPeerIds,
          builder: (context, peerIds, _) => CustomScrollView(
            slivers: [
              if (peerIds.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: ChatsEmptyState(),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) {
                        final peerId = peerIds[index];
                        return _ChatListRow(
                          key: ValueKey<String>('chat-$peerId'),
                          item: widget.controller.chatListReadModel.itemForPeer(
                            peerId,
                          ),
                          isLast: index == peerIds.length - 1,
                          controller: widget.controller,
                          presenceService: widget.presenceService,
                          avatarService: widget.avatarService,
                          peerProfile: widget.peerProfile,
                          notificationMutes: widget.notificationMutes,
                          performanceTelemetry: widget.performanceTelemetry,
                          isVisible: widget.isVisible,
                          onDeleteRequested: _confirmAndDeleteChat,
                        );
                      },
                      childCount: peerIds.length,
                      findChildIndexCallback: (key) {
                        if (key is! ValueKey<String> ||
                            !key.value.startsWith('chat-')) {
                          return null;
                        }
                        final index = peerIds.indexOf(
                          key.value.substring('chat-'.length),
                        );
                        return index < 0 ? null : index;
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showCreateChatTypeSheet() async {
    final selectedType = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  leading: const Icon(Icons.person_add_alt_1_rounded),
                  title: Text(context.strings.directChat),
                  onTap: () => Navigator.pop(ctx, 'direct'),
                ),
                ListTile(
                  leading: const Icon(Icons.groups_2_rounded),
                  title: Text(context.strings.groupChat),
                  onTap: () => Navigator.pop(ctx, 'group'),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (!mounted || selectedType == null) {
      return;
    }
    if (selectedType == 'direct') {
      await _showCreateDirectChatSheet();
      return;
    }
    await _showCreateGroupChatSheet();
  }

  Future<void> _showCreateDirectChatSheet() async {
    final contacts = widget.controller.getContacts();
    if (contacts.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.addContactsFirst)));
      return;
    }

    final selected = await showModalBottomSheet<Chat>(
      context: context,
      builder: (ctx) {
        return SafeArea(
          child: ListView.separated(
            itemCount: contacts.length,
            separatorBuilder: (_, index) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final contact = contacts[index];
              return ListTile(
                key: ValueKey<String>('direct-contact-${contact.peerId}'),
                leading: const CircleAvatar(child: Icon(Icons.person_rounded)),
                title: Text(
                  widget.peerProfile
                      .readForPeer(contact.peerId)
                      .preferredDisplayName,
                ),
                subtitle: Text(contact.shortId()),
                onTap: () async {
                  final chat = await widget.controller.createDirectChat(
                    peerId: contact.peerId,
                    name: contact.name,
                  );
                  if (!context.mounted) {
                    return;
                  }
                  Navigator.pop(context, chat);
                },
              );
            },
          ),
        );
      },
    );

    if (!mounted || selected == null) {
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          chat: selected,
          controller: widget.controller,
          presenceService: widget.presenceService,
          avatarService: widget.avatarService,
          peerProfile: widget.peerProfile,
          notificationMutes: widget.notificationMutes,
          performanceTelemetry: widget.performanceTelemetry,
        ),
      ),
    );
  }

  Future<void> _showCreateGroupChatSheet() async {
    final contacts = widget.controller.getContacts();
    if (contacts.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.addContactsFirst)));
      return;
    }

    final nameCtrl = TextEditingController();
    final selectedPeerIds = <String>{};
    var isCreating = false;

    final createdChat = await showModalBottomSheet<Chat>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setLocalState) {
            final canCreate =
                !isCreating &&
                nameCtrl.text.trim().isNotEmpty &&
                selectedPeerIds.isNotEmpty;
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.only(
                  left: 16,
                  right: 16,
                  top: 16,
                  bottom: MediaQuery.of(context).viewInsets.bottom + 16,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.strings.createGroupChat,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameCtrl,
                      decoration: InputDecoration(
                        labelText: context.strings.chatName,
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (_) => setLocalState(() {}),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      context.strings.members,
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 260,
                      child: ListView.builder(
                        itemCount: contacts.length,
                        itemBuilder: (context, index) {
                          final contact = contacts[index];
                          final selected = selectedPeerIds.contains(
                            contact.peerId,
                          );
                          return CheckboxListTile(
                            key: ValueKey<String>(
                              'group-contact-${contact.peerId}',
                            ),
                            value: selected,
                            controlAffinity: ListTileControlAffinity.leading,
                            title: Text(
                              widget.peerProfile
                                  .readForPeer(contact.peerId)
                                  .preferredDisplayName,
                            ),
                            subtitle: Text(contact.shortId()),
                            onChanged: isCreating
                                ? null
                                : (value) {
                                    setLocalState(() {
                                      if (value == true) {
                                        selectedPeerIds.add(contact.peerId);
                                      } else {
                                        selectedPeerIds.remove(contact.peerId);
                                      }
                                    });
                                  },
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: isCreating
                                ? null
                                : () => Navigator.pop(context),
                            child: Text(context.strings.cancel),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton(
                            onPressed: canCreate
                                ? () async {
                                    setLocalState(() {
                                      isCreating = true;
                                    });
                                    try {
                                      final chat = await widget.controller
                                          .createGroupChat(
                                            name: nameCtrl.text.trim(),
                                            memberPeerIds: selectedPeerIds
                                                .toList(growable: false),
                                          );
                                      if (!context.mounted) {
                                        return;
                                      }
                                      Navigator.pop(context, chat);
                                    } catch (_) {
                                      if (!context.mounted) {
                                        return;
                                      }
                                      setLocalState(() {
                                        isCreating = false;
                                      });
                                    }
                                  }
                                : null,
                            child: Text(
                              isCreating
                                  ? context.strings.creatingGroupChat
                                  : context.strings.create,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );

    if (!mounted || createdChat == null) {
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          chat: createdChat,
          controller: widget.controller,
          presenceService: widget.presenceService,
          avatarService: widget.avatarService,
          peerProfile: widget.peerProfile,
          notificationMutes: widget.notificationMutes,
          performanceTelemetry: widget.performanceTelemetry,
        ),
      ),
    );
  }

  Future<bool> _confirmAndDeleteChat(Chat chat) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) {
        final strings = dialogContext.strings;
        return AlertDialog(
          title: Text(strings.deleteChatTitle),
          content: Text(_deleteChatDialogContent(chat, strings)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.red.shade600,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(strings.delete),
            ),
          ],
        );
      },
    );
    if (confirmed != true) {
      return false;
    }

    try {
      await widget.controller.deleteChat(chat.peerId);
      if (!mounted) {
        return true;
      }
      return true;
    } catch (error) {
      if (!mounted) {
        return false;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.deleteChatError(error))),
      );
      return false;
    }
  }

  String _deleteChatDialogContent(Chat chat, AppStrings strings) {
    if (!chat.isGroup) {
      return strings.deleteChatContent(
        widget.peerProfile.readForPeer(chat.peerId).preferredDisplayName,
      );
    }
    final isOwner = chat.ownerPeerId == widget.controller.localPeerId;
    return isOwner
        ? strings.deleteGroupChatContent(chat.name)
        : strings.deleteGroupChatLocalContent(chat.name);
  }
}

class _ChatListRow extends StatelessWidget {
  const _ChatListRow({
    super.key,
    required this.item,
    required this.isLast,
    required this.controller,
    required this.presenceService,
    required this.avatarService,
    required this.peerProfile,
    required this.notificationMutes,
    required this.performanceTelemetry,
    required this.onDeleteRequested,
    required this.isVisible,
  });

  final ValueListenable<ChatListItem?> item;
  final bool isLast;
  final ChatController controller;
  final PresenceService presenceService;
  final AvatarService avatarService;
  final PeerProfileReadApi peerProfile;
  final NotificationMutePreferences? notificationMutes;
  final UiPerformanceTelemetry? performanceTelemetry;
  final Future<bool> Function(Chat chat) onDeleteRequested;
  final bool isVisible;

  @override
  Widget build(BuildContext context) {
    return _VisibilityAwareValueListenableBuilder<ChatListItem?>(
      isVisible: isVisible,
      valueListenable: item,
      builder: (context, value, _) {
        if (value == null) return const SizedBox.shrink();
        final chat = value.chat;
        return Padding(
          padding: EdgeInsets.only(
            bottom: isLast ? 0 : CompactCardTileStyles.tileSeparatorHeight,
          ),
          child: PeerDisplayNameBuilder(
            peerId: chat.peerId,
            profile: peerProfile,
            isActive: isVisible && !chat.isGroup,
            builder: (context, displayName) => ChatTile(
              preview: value.preview,
              unreadCount: value.unreadCount,
              displayName: chat.isGroup ? value.name : displayName,
              chat: chat,
              avatar: PeerAvatar(
                peerId: chat.peerId,
                displayName: chat.isGroup ? value.name : displayName,
                avatarService: avatarService,
                imagePath: chat.isGroup ? chat.avatarPath : null,
                size: CompactCardTileStyles.avatarSize,
                isActive: isVisible,
              ),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ChatScreen(
                      chat: chat,
                      controller: controller,
                      presenceService: presenceService,
                      avatarService: avatarService,
                      peerProfile: peerProfile,
                      notificationMutes: notificationMutes,
                      performanceTelemetry: performanceTelemetry,
                    ),
                  ),
                );
              },
              onDeleteRequested: () => onDeleteRequested(chat),
            ),
          ),
        );
      },
    );
  }
}

class _VisibilityAwareValueListenableBuilder<T> extends StatefulWidget {
  const _VisibilityAwareValueListenableBuilder({
    required this.valueListenable,
    required this.isVisible,
    required this.builder,
  });

  final ValueListenable<T> valueListenable;
  final bool isVisible;
  final ValueWidgetBuilder<T> builder;

  @override
  State<_VisibilityAwareValueListenableBuilder<T>> createState() =>
      _VisibilityAwareValueListenableBuilderState<T>();
}

class _VisibilityAwareValueListenableBuilderState<T>
    extends State<_VisibilityAwareValueListenableBuilder<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.valueListenable.value;
    _updateSubscription();
  }

  @override
  void didUpdateWidget(
    covariant _VisibilityAwareValueListenableBuilder<T> oldWidget,
  ) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.valueListenable != widget.valueListenable) {
      oldWidget.valueListenable.removeListener(_handleValueChanged);
      _value = widget.valueListenable.value;
    }
    if (oldWidget.isVisible != widget.isVisible ||
        oldWidget.valueListenable != widget.valueListenable) {
      _updateSubscription();
    }
  }

  void _updateSubscription() {
    widget.valueListenable.removeListener(_handleValueChanged);
    if (widget.isVisible) {
      _value = widget.valueListenable.value;
      widget.valueListenable.addListener(_handleValueChanged);
    }
  }

  void _handleValueChanged() {
    if (!mounted || !widget.isVisible) return;
    setState(() => _value = widget.valueListenable.value);
  }

  @override
  void dispose() {
    widget.valueListenable.removeListener(_handleValueChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value, null);
}
