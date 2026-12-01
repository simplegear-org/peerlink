// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/material.dart';
import 'dart:async';

import '../../core/calls/call_log_entry.dart';
import '../../core/calls/call_models.dart';
import '../../core/node/node_capability_apis.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import '../localization/app_strings.dart';
import '../state/chat_controller.dart';
import '../state/calls_controller.dart';
import '../state/contacts_controller.dart';
import '../../features/profile/application/avatar_service.dart';
import '../../features/profile/application/peer_profile_read_model.dart';
import '../../features/notifications/application/notification_mute_preferences.dart';
import '../state/presence_service.dart';
import '../theme/app_theme.dart';
import 'chat_screen.dart';
import 'calls_screen_styles.dart';
import 'calls_screen_view.dart';
import '../performance/ui_performance_telemetry.dart';

class CallsScreen extends StatefulWidget {
  final bool isVisible;
  final CallsApi calls;
  final ChatController controller;
  final CallsController callsController;
  final ContactsController contactsController;
  final PresenceService presenceService;
  final AvatarService avatarService;
  final PeerProfileReadApi peerProfile;
  final NotificationMutePreferences? notificationMutes;
  final UiPerformanceTelemetry? performanceTelemetry;
  final int refreshVersion;
  final Future<void> Function()? onHistoryChanged;

  const CallsScreen({
    super.key,
    this.isVisible = true,
    required this.calls,
    required this.controller,
    required this.callsController,
    required this.contactsController,
    required this.presenceService,
    required this.avatarService,
    required this.peerProfile,
    this.notificationMutes,
    this.performanceTelemetry,
    required this.refreshVersion,
    this.onHistoryChanged,
  });

  @override
  State<CallsScreen> createState() => _CallsScreenState();
}

class _CallsScreenState extends State<CallsScreen> {
  List<CallLogEntry> _entries = const <CallLogEntry>[];
  bool _loading = true;
  String? _callingPeerId;
  StreamSubscription<String>? _nameSubscription;

  @override
  void initState() {
    super.initState();
    widget.contactsController.addListener(_handleContactsChanged);
    _nameSubscription = widget.peerProfile.updatesStream.listen((peerId) {
      if (_entries.any((entry) => entry.peerId == peerId)) {
        _handleContactsChanged();
      }
    });
    if (widget.isVisible) {
      _load();
    }
  }

  @override
  void didUpdateWidget(covariant CallsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.contactsController != widget.contactsController) {
      oldWidget.contactsController.removeListener(_handleContactsChanged);
      widget.contactsController.addListener(_handleContactsChanged);
    }
    if (!oldWidget.isVisible && widget.isVisible) {
      _load();
    } else if (widget.isVisible &&
        oldWidget.refreshVersion != widget.refreshVersion) {
      _load();
    }
  }

  @override
  void dispose() {
    _nameSubscription?.cancel();
    widget.contactsController.removeListener(_handleContactsChanged);
    super.dispose();
  }

  void _handleContactsChanged() {
    if (!mounted || !widget.isVisible) {
      return;
    }
    setState(() {});
  }

  Future<void> _load() async {
    final entries = await widget.callsController.loadEntries();
    if (!mounted) {
      return;
    }
    if (!widget.isVisible) {
      _entries = entries;
      _loading = false;
      return;
    }
    setState(() {
      _entries = entries;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final items = _groupedEntries(_entries);

    return Scaffold(
      appBar: AppBar(title: Text(context.strings.calls)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _entries.isEmpty
          ? const CallsEmptyState()
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              itemCount: items.length,
              separatorBuilder: (_, _) =>
                  const SizedBox(height: CallsScreenStyles.tileSeparatorHeight),
              itemBuilder: (context, index) {
                final item = items[index];
                final data = _tileData(item);
                return CallHistoryTile(
                  key: ValueKey('call-${item.primary.id}-${item.missedCount}'),
                  data: data,
                  onTap: () => _redial(item),
                  onLongPress: () => _showEntryActions(item),
                  onCallTap: () => _redial(item),
                  onDeleteRequested: () => _confirmDeleteEntry(item),
                );
              },
            ),
    );
  }

  CallHistoryTileData _tileData(_CallListItem item) {
    final entry = item.primary;
    return CallHistoryTileData(
      entry: entry,
      icon: _iconFor(entry),
      statusColor: _statusColor(entry.status),
      displayName: _displayName(entry),
      isCalling: _callingPeerId == entry.peerId,
      missedCount: item.missedCount,
      subtitle: _subtitle(item),
      timeLabel: _timeLabel(entry),
      durationLabel: _durationLabel(entry),
    );
  }

  List<_CallListItem> _groupedEntries(List<CallLogEntry> entries) {
    final grouped = <String, _CallListItem>{};
    final ungrouped = <_CallListItem>[];
    for (final entry in entries) {
      final peerId = entry.peerId.trim();
      if (peerId.isEmpty) {
        ungrouped.add(_CallListItem(entries: <CallLogEntry>[entry]));
        continue;
      }
      final existing = grouped[peerId];
      if (existing == null) {
        grouped[peerId] = _CallListItem(entries: <CallLogEntry>[entry]);
      } else {
        existing.entries.add(entry);
      }
    }
    final items = <_CallListItem>[...grouped.values, ...ungrouped];
    for (final item in items) {
      item.entries.sort((a, b) => b.endedAt.compareTo(a.endedAt));
    }
    items.sort((a, b) => b.primary.endedAt.compareTo(a.primary.endedAt));
    return items;
  }

  Future<void> _redial(_CallListItem item) async {
    if (!widget.controller.networkReady) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.offline)));
      return;
    }
    final entry = item.primary;
    if (entry.peerId.trim().isEmpty) {
      return;
    }

    setState(() {
      _callingPeerId = entry.peerId;
    });

    try {
      await widget.calls.startCall(entry.peerId);
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.callStartError(error))),
      );
    } finally {
      if (mounted) {
        setState(() {
          if (_callingPeerId == entry.peerId) {
            _callingPeerId = null;
          }
        });
      }
    }
  }

  Future<void> _showEntryActions(_CallListItem item) async {
    final action = await showModalBottomSheet<_CallEntryAction>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.call_rounded),
                title: Text(context.strings.callBack),
                onTap: () => Navigator.of(context).pop(_CallEntryAction.redial),
              ),
              ListTile(
                leading: const Icon(Icons.chat_bubble_outline_rounded),
                title: Text(context.strings.openChat),
                onTap: () =>
                    Navigator.of(context).pop(_CallEntryAction.openChat),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline_rounded),
                title: Text(context.strings.deleteFromHistory),
                onTap: () => Navigator.of(context).pop(_CallEntryAction.delete),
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
      case _CallEntryAction.redial:
        await _redial(item);
        return;
      case _CallEntryAction.openChat:
        await _openChat(item.primary);
        return;
      case _CallEntryAction.delete:
        await _deleteEntry(item);
        return;
    }
  }

  Future<void> _openChat(CallLogEntry entry) async {
    final peerId = entry.peerId.trim();
    if (peerId.isEmpty) {
      return;
    }

    await widget.controller.ensureChatLoaded(peerId);
    if (!mounted) {
      return;
    }

    final chat =
        widget.controller.chats[peerId] ??
        Chat(peerId: peerId, name: _displayName(entry));

    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          chat: chat,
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

  Future<void> _deleteEntry(_CallListItem item) async {
    await widget.callsController.deleteEntries(item.entries);
    await _load();
    if (widget.onHistoryChanged != null) {
      await widget.onHistoryChanged!();
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          item.missedCount > 1
              ? context.strings.missedGroupDeleted
              : context.strings.callDeleted,
        ),
      ),
    );
  }

  Future<bool> _confirmDeleteEntry(_CallListItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) {
        final strings = dialogContext.strings;
        return AlertDialog(
          title: Text(strings.deleteEntryTitle),
          content: Text(
            item.missedCount > 1
                ? strings.deleteMissedGroupMessage
                : strings.deleteCallMessage,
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
    await _deleteEntry(item);
    return true;
  }

  IconData _iconFor(CallLogEntry entry) {
    if (entry.direction == CallDirection.incoming) {
      switch (entry.status) {
        case CallLogStatus.completed:
          return Icons.call_received_rounded;
        case CallLogStatus.missed:
          return Icons.call_missed_rounded;
        case CallLogStatus.declined:
          return Icons.call_end_rounded;
        case CallLogStatus.canceled:
          return Icons.call_end_rounded;
        case CallLogStatus.busy:
          return Icons.phone_disabled_rounded;
        case CallLogStatus.failed:
          return Icons.error_outline_rounded;
      }
    }
    switch (entry.status) {
      case CallLogStatus.completed:
        return Icons.call_made_rounded;
      case CallLogStatus.missed:
        return Icons.phone_missed_rounded;
      case CallLogStatus.declined:
        return Icons.call_end_rounded;
      case CallLogStatus.canceled:
        return Icons.cancel_outlined;
      case CallLogStatus.busy:
        return Icons.phone_disabled_rounded;
      case CallLogStatus.failed:
        return Icons.error_outline_rounded;
    }
  }

  Color _statusColor(CallLogStatus status) {
    switch (status) {
      case CallLogStatus.completed:
        return AppTheme.pine;
      case CallLogStatus.missed:
        return Colors.orange.shade700;
      case CallLogStatus.declined:
      case CallLogStatus.canceled:
      case CallLogStatus.failed:
        return Colors.red.shade400;
      case CallLogStatus.busy:
        return Colors.blueGrey.shade600;
    }
  }

  String _subtitle(_CallListItem item) {
    final entry = item.primary;
    final direction = entry.direction == CallDirection.incoming
        ? context.strings.incoming
        : context.strings.outgoing;
    return '$direction • ${_statusLabel(entry.status)}';
  }

  String _statusLabel(CallLogStatus status) {
    switch (status) {
      case CallLogStatus.completed:
        return context.strings.ended;
      case CallLogStatus.missed:
        return context.strings.missed;
      case CallLogStatus.declined:
        return context.strings.rejected;
      case CallLogStatus.canceled:
        return context.strings.canceled;
      case CallLogStatus.busy:
        return context.strings.busy;
      case CallLogStatus.failed:
        return context.strings.callError;
    }
  }

  String _timeLabel(CallLogEntry entry) {
    final value = entry.endedAt;
    final day = value.day.toString().padLeft(2, '0');
    final month = value.month.toString().padLeft(2, '0');
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '$day.$month $hour:$minute';
  }

  String _durationLabel(CallLogEntry entry) {
    final seconds = entry.durationSeconds;
    if (seconds <= 0) {
      return '00:00';
    }
    final minutes = (seconds ~/ 60).toString().padLeft(2, '0');
    final rest = (seconds % 60).toString().padLeft(2, '0');
    return '$minutes:$rest';
  }

  String _displayName(CallLogEntry entry) {
    return widget.peerProfile.readForPeer(entry.peerId).preferredDisplayName;
  }
}

class _CallListItem {
  final List<CallLogEntry> entries;

  _CallListItem({required this.entries});

  CallLogEntry get primary => entries.first;
  int get missedCount => entries
      .where(
        (entry) =>
            entry.status == CallLogStatus.missed &&
            entry.direction == CallDirection.incoming,
      )
      .length;
}

enum _CallEntryAction { redial, openChat, delete }
