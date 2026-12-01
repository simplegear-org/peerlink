// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../models/contact.dart';
import '../state/chat_controller.dart';
import '../state/contacts_controller.dart';
import '../../features/profile/application/avatar_service.dart';
import '../../features/profile/application/peer_profile_read_model.dart';
import '../../features/notifications/application/notification_mute_preferences.dart';
import '../state/presence_service.dart';
import '../state/settings_controller.dart';
import '../localization/app_strings.dart';
import '../theme/app_theme.dart';
import '../performance/ui_performance_telemetry.dart';
import '../widgets/server_config_import_dialog.dart';
import '../widgets/compact_card_tile_styles.dart';
import '../widgets/contact_tile.dart';
import '../widgets/peer_display_name_builder.dart';
import '../widgets/peer_avatar.dart';
import 'chat_screen_helpers.dart';
import 'chat_screen.dart';
import 'chat_report_actions.dart';
import 'contacts_screen_view.dart';
import 'qr_scan_screen.dart';

enum _ContactAction { rename, block, unblock }

class _ContactPresenceStatus extends StatefulWidget {
  final String peerId;
  final PresenceService presenceService;
  final DateTime? fallbackLastSeenAt;
  final bool isVisible;

  const _ContactPresenceStatus({
    required this.peerId,
    required this.presenceService,
    required this.fallbackLastSeenAt,
    required this.isVisible,
  });

  @override
  State<_ContactPresenceStatus> createState() => _ContactPresenceStatusState();
}

class _ContactPresenceStatusState extends State<_ContactPresenceStatus> {
  late ValueListenable<PeerPresenceSnapshot> _snapshotListenable;
  late PeerPresenceSnapshot _snapshot;

  @override
  void initState() {
    super.initState();
    _snapshotListenable = widget.presenceService.snapshotForPeer(widget.peerId);
    _snapshot = _snapshotListenable.value;
    _updateSubscription();
  }

  @override
  void didUpdateWidget(covariant _ContactPresenceStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.presenceService != widget.presenceService ||
        oldWidget.peerId != widget.peerId) {
      _snapshotListenable.removeListener(_handleSnapshotChanged);
      _snapshotListenable = widget.presenceService.snapshotForPeer(
        widget.peerId,
      );
      _snapshot = _snapshotListenable.value;
    }
    if (oldWidget.isVisible != widget.isVisible ||
        oldWidget.presenceService != widget.presenceService ||
        oldWidget.peerId != widget.peerId) {
      _updateSubscription();
    }
  }

  void _updateSubscription() {
    _snapshotListenable.removeListener(_handleSnapshotChanged);
    if (widget.isVisible) {
      _snapshot = _snapshotListenable.value;
      _snapshotListenable.addListener(_handleSnapshotChanged);
    }
  }

  void _handleSnapshotChanged() {
    if (!mounted || !widget.isVisible) return;
    setState(() => _snapshot = _snapshotListenable.value);
  }

  @override
  void dispose() {
    _snapshotListenable.removeListener(_handleSnapshotChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = ChatScreenHelpers.lastSeenLabel(
      isPeerOnline: _snapshot.isOnline,
      lastSeenAt: _snapshot.lastSeenAt,
      fallbackLastSeenAt: widget.fallbackLastSeenAt,
      strings: context.strings,
    );
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(
        context,
      ).textTheme.bodySmall?.copyWith(color: AppTheme.muted),
    );
  }
}

class ContactsScreen extends StatefulWidget {
  final bool isVisible;
  final ChatController controller;
  final ContactsController contactsController;
  final SettingsController settingsController;
  final PresenceService presenceService;
  final AvatarService avatarService;
  final PeerProfileReadApi peerProfile;
  final NotificationMutePreferences? notificationMutes;
  final UiPerformanceTelemetry? performanceTelemetry;
  final Future<String> Function() createInviteUrl;

  const ContactsScreen({
    super.key,
    this.isVisible = true,
    required this.controller,
    required this.contactsController,
    required this.settingsController,
    required this.presenceService,
    required this.avatarService,
    required this.peerProfile,
    this.notificationMutes,
    this.performanceTelemetry,
    required this.createInviteUrl,
  });

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  late final ContactsController controller;

  @override
  void initState() {
    super.initState();
    developer.log('[ui] ContactsScreen.initState');
    controller = widget.contactsController;
    controller.loadIntoMemory();
    controller.addListener(_handleContactsChanged);
  }

  void _handleContactsChanged() {
    if (!mounted || !widget.isVisible) {
      return;
    }
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant ContactsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isVisible && widget.isVisible && mounted) {
      setState(() {});
    }
  }

  void addContactDialog() {
    final nameCtrl = TextEditingController();
    final idCtrl = TextEditingController();

    showDialog(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) {
        final strings = dialogContext.strings;
        return AlertDialog(
          title: Text(strings.newContact),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: InputDecoration(labelText: strings.name),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: idCtrl,
                      decoration: InputDecoration(labelText: strings.peerId),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(Icons.qr_code_scanner_rounded),
                    onPressed: () async {
                      final result = await Navigator.of(dialogContext).push(
                        MaterialPageRoute(builder: (_) => const QrScanScreen()),
                      );
                      if (!mounted) {
                        return;
                      }
                      if (result is String && result.isNotEmpty) {
                        final handled = await _tryImportServerConfigFromQr(
                          result,
                        );
                        if (handled) {
                          return;
                        }
                        final inviteHandled = await _tryImportInviteFromQr(
                          result,
                        );
                        if (inviteHandled) {
                          if (dialogContext.mounted) {
                            Navigator.pop(dialogContext);
                          }
                          return;
                        }
                        final parsedPeerId = widget.settingsController
                            .extractPeerIdFromUserQr(result);
                        final identityBundle = widget.settingsController
                            .extractIdentityBundleV3FromUserQr(result);
                        final displayName = widget.settingsController
                            .extractDisplayNameFromUserQr(result);
                        if (parsedPeerId != null &&
                            parsedPeerId.isNotEmpty &&
                            identityBundle != null) {
                          await widget.settingsController.identity
                              .trustPeerIdentityBundleV3(
                                identityBundle,
                                expectedPeerId: parsedPeerId,
                              );
                        }
                        idCtrl.text =
                            (parsedPeerId != null && parsedPeerId.isNotEmpty)
                            ? parsedPeerId
                            : result;
                        if (displayName != null) {
                          nameCtrl.text = displayName;
                        }
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () {
                unawaited(
                  controller.addContact(
                    Contact(peerId: idCtrl.text, name: nameCtrl.text),
                  ),
                );
                Navigator.pop(dialogContext);
              },
              child: Text(strings.add),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    developer.log(
      '[ui] ContactsScreen.build contacts=${controller.contacts.length}',
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(strings.contacts),
        actions: [
          TextButton(onPressed: _showInviteSheet, child: Text(strings.invite)),
          const SizedBox(width: 8),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: addContactDialog,
        child: const Icon(Icons.add),
      ),
      body: CustomScrollView(
        slivers: [
          if (controller.contacts.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: const ContactsEmptyState(),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final contact = controller.contacts[index];
                    final isBlocked = widget.controller.isPeerBlocked(
                      contact.peerId,
                    );

                    return Padding(
                      key: ValueKey<String>('contact-${contact.peerId}'),
                      padding: EdgeInsets.only(
                        bottom: index == controller.contacts.length - 1
                            ? 0
                            : CompactCardTileStyles.tileSeparatorHeight,
                      ),
                      child: PeerDisplayNameBuilder(
                        peerId: contact.peerId,
                        profile: widget.peerProfile,
                        isActive: widget.isVisible,
                        builder: (context, displayName) => ContactTile(
                          contact: contact,
                          displayName: displayName,
                          avatar: PeerAvatar(
                            peerId: contact.peerId,
                            displayName: displayName,
                            avatarService: widget.avatarService,
                            size: CompactCardTileStyles.avatarSize,
                            isActive: widget.isVisible,
                          ),
                          status: _ContactPresenceStatus(
                            peerId: contact.peerId,
                            presenceService: widget.presenceService,
                            fallbackLastSeenAt: _contactFallbackLastSeenAt(
                              contact.peerId,
                            ),
                            isVisible: widget.isVisible,
                          ),
                          trailing: isBlocked
                              ? Tooltip(
                                  message: strings.blockedUsers,
                                  child: Icon(
                                    Icons.block_rounded,
                                    color: Theme.of(context).colorScheme.error,
                                    size: 20,
                                  ),
                                )
                              : null,
                          onLongPress: () {
                            unawaited(_showContactMenu(contact));
                          },
                          onTap: () {
                            final chat = widget.controller.openChat(
                              contact.peerId,
                              contact.name,
                            );
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => ChatScreen(
                                  chat: chat,
                                  controller: widget.controller,
                                  presenceService: widget.presenceService,
                                  avatarService: widget.avatarService,
                                  peerProfile: widget.peerProfile,
                                  notificationMutes: widget.notificationMutes,
                                  performanceTelemetry:
                                      widget.performanceTelemetry,
                                ),
                              ),
                            ).then((_) => setState(() {}));
                          },
                          onDeleteRequested: () =>
                              _confirmAndRemoveContact(contact),
                        ),
                      ),
                    );
                  },
                  childCount: controller.contacts.length,
                  findChildIndexCallback: (key) {
                    if (key is! ValueKey<String> ||
                        !key.value.startsWith('contact-')) {
                      return null;
                    }
                    final peerId = key.value.substring('contact-'.length);
                    final index = controller.contacts.indexWhere(
                      (contact) => contact.peerId == peerId,
                    );
                    return index < 0 ? null : index;
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    controller.removeListener(_handleContactsChanged);
    super.dispose();
  }

  DateTime? _contactFallbackLastSeenAt(String peerId) {
    final chat = widget.controller.chats[peerId];
    if (chat != null) {
      for (var i = chat.messages.length - 1; i >= 0; i--) {
        final message = chat.messages[i];
        if (message.incoming) {
          return message.timestamp;
        }
      }
      if (chat.previewMessage?.incoming == true) {
        return chat.previewMessage!.timestamp;
      }
    }
    return null;
  }

  Future<void> _showContactMenu(Contact contact) async {
    final action = await showModalBottomSheet<_ContactAction>(
      context: context,
      useRootNavigator: false,
      builder: (sheetContext) {
        final strings = sheetContext.strings;
        final isBlocked = widget.controller.isPeerBlocked(contact.peerId);
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: Text(strings.renameContact),
                onTap: () {
                  Navigator.pop(sheetContext, _ContactAction.rename);
                },
              ),
              ListTile(
                leading: Icon(
                  isBlocked ? Icons.remove_circle_outline : Icons.block,
                ),
                title: Text(
                  isBlocked ? strings.unblockUser : strings.blockUser,
                ),
                onTap: () {
                  Navigator.pop(
                    sheetContext,
                    isBlocked ? _ContactAction.unblock : _ContactAction.block,
                  );
                },
              ),
            ],
          ),
        );
      },
    );

    if (!mounted || action == null) {
      return;
    }
    switch (action) {
      case _ContactAction.rename:
        await _showRenameContactDialog(contact);
      case _ContactAction.block:
        await const ChatReportActions().blockAndReportUser(
          context: context,
          peerId: contact.peerId,
          controller: widget.controller,
        );
        if (mounted) {
          setState(() {});
        }
      case _ContactAction.unblock:
        await widget.controller.unblockPeer(contact.peerId);
        if (mounted) {
          setState(() {});
        }
    }
  }

  Future<void> _showRenameContactDialog(Contact contact) async {
    final initialName = contact.name.trim();
    final nameCtrl = TextEditingController(
      text: initialName == contact.peerId ? '' : initialName,
    );

    try {
      final nextName = await showDialog<String>(
        context: context,
        useRootNavigator: false,
        builder: (dialogContext) {
          final strings = dialogContext.strings;
          return StatefulBuilder(
            builder: (context, setDialogState) {
              final canSave = nameCtrl.text.trim().isNotEmpty;
              return AlertDialog(
                title: Text(strings.renameContact),
                content: TextField(
                  controller: nameCtrl,
                  autofocus: true,
                  decoration: InputDecoration(labelText: strings.contactName),
                  textInputAction: TextInputAction.done,
                  onChanged: (_) => setDialogState(() {}),
                  onSubmitted: (_) {
                    final value = nameCtrl.text.trim();
                    if (value.isNotEmpty) {
                      Navigator.pop(dialogContext, value);
                    }
                  },
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(strings.cancel),
                  ),
                  FilledButton(
                    onPressed: canSave
                        ? () {
                            Navigator.pop(dialogContext, nameCtrl.text.trim());
                          }
                        : null,
                    child: Text(strings.save),
                  ),
                ],
              );
            },
          );
        },
      );

      if (nextName == null || nextName.trim().isEmpty) {
        return;
      }
      final normalizedName = nextName.trim();
      await controller.renameContact(contact.peerId, normalizedName);
      await widget.controller.addOrUpdateContact(
        peerId: contact.peerId,
        name: normalizedName,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.contactRenamed(normalizedName))),
      );
    } finally {
      nameCtrl.dispose();
    }
  }

  Future<void> _showInviteSheet() async {
    try {
      final inviteUrl = await widget.createInviteUrl();
      if (!mounted) return;
      await SharePlus.instance.share(ShareParams(text: inviteUrl));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  // ignore: unused_element
  Future<void> _showLegacyInviteSheet() async {
    await widget.settingsController.initialize();
    if (!mounted) {
      return;
    }
    final inviteDeepLink = widget.settingsController.exportInviteDeepLink();
    final inviteShareLink = widget.settingsController.exportInviteShareLink();
    final peerId = widget.settingsController.peerId;

    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: false,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      shape: const RoundedRectangleBorder(),
      clipBehavior: Clip.none,
      builder: (sheetContext) {
        final strings = sheetContext.strings;
        final theme = Theme.of(sheetContext);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: AppTheme.paper,
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: AppTheme.stroke),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          strings.inviteTitle,
                          style: theme.textTheme.titleLarge,
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.pop(sheetContext),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    strings.inviteDescription,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: AppTheme.muted,
                    ),
                  ),
                  const SizedBox(height: 18),
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: QrImageView(data: inviteDeepLink, size: 220),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    strings.peerId,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: AppTheme.muted,
                    ),
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    peerId,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: AppTheme.ink,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () {
                        unawaited(
                          SharePlus.instance.share(
                            ShareParams(
                              text: strings.inviteShareText(
                                peerId,
                                inviteDeepLink,
                                inviteShareLink,
                              ),
                            ),
                          ),
                        );
                      },
                      icon: const Icon(Icons.ios_share_rounded),
                      label: Text(strings.sharePeer),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<bool> _tryImportInviteFromQr(String raw) async {
    try {
      final settingsController = widget.settingsController;
      await settingsController.initialize();
      final invite = settingsController.parseInviteDeepLink(raw);
      if (invite.peerId == settingsController.peerId) {
        return true;
      }
      await settingsController.importServerConfigPayload(
        invite.serverConfig,
        mode: ServerConfigImportMode.merge,
      );
      final identityBundle = invite.identityBundleV3;
      if (identityBundle != null) {
        final trusted = await settingsController.identity
            .trustPeerIdentityBundleV3(
              identityBundle,
              expectedPeerId: invite.peerId,
            );
        if (!trusted) {
          return false;
        }
      }
      final displayName = invite.displayName?.trim().isNotEmpty == true
          ? invite.displayName!.trim()
          : invite.peerId;
      await controller.addOrUpdateContact(
        Contact(
          peerId: invite.peerId,
          name: displayName,
          displayNameSource: invite.displayName?.trim().isNotEmpty == true
              ? ContactDisplayNameSource.inviteUsername
              : ContactDisplayNameSource.peerIdFallback,
        ),
      );
      await settingsController.sendInviteUsernameToPeer(invite.peerId);
      if (!mounted) {
        return true;
      }
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.strings.contactAdded(
              widget.peerProfile
                  .readForPeer(invite.peerId)
                  .preferredDisplayName,
            ),
          ),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _tryImportServerConfigFromQr(String raw) async {
    try {
      final settingsController = widget.settingsController;
      await settingsController.initialize();
      final payload = settingsController.parseServerConfigQrPayload(raw);
      if (!mounted) {
        return true;
      }
      final mode = await showServerConfigImportDialog(
        context,
        controller: settingsController,
        payload: payload,
      );
      if (mode == null) {
        return true;
      }
      await settingsController.importServerConfigPayload(payload, mode: mode);
      if (!mounted) {
        return true;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            mode == ServerConfigImportMode.replace
                ? context.strings.serverSettingsReplaced
                : context.strings.serverSettingsMerged,
          ),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _removeContact(String peerId) async {
    await controller.removeContact(peerId);
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  Future<bool> _confirmAndRemoveContact(Contact contact) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) {
        final strings = dialogContext.strings;
        return AlertDialog(
          title: Text(strings.deleteContactTitle),
          content: Text(
            strings.deleteContactContent(
              widget.peerProfile
                  .readForPeer(contact.peerId)
                  .preferredDisplayName,
            ),
          ),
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
    await _removeContact(contact.peerId);
    return true;
  }
}
