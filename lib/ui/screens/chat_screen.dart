// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import '../widgets/local_media_scope.dart';
import 'dart:async';
import 'dart:io';
import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../features/profile/application/avatar_service.dart';
import '../../features/profile/application/peer_profile_read_model.dart';
import '../localization/app_strings.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/chat/application/chat_message_feed_read_model.dart';
import '../state/chat_controller.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';
import '../state/chat_forward_service.dart';
import '../state/presence_service.dart';
import 'chat_screen_actions.dart';
import 'chat_screen_app_bar.dart';
import 'chat_screen_audio_actions.dart';
import 'chat_screen_back_swipe_coordinator.dart';
import 'chat_screen_composer_coordinator.dart';
import 'chat_screen_lifecycle.dart';
import 'chat_screen_media_actions.dart';
import 'chat_screen_message_list.dart';
import 'group_info_screen.dart';
import 'peer_profile_screen.dart';
import 'chat_screen_presenter.dart';
import 'chat_report_actions.dart';
import 'chat_screen_scroll_coordinator.dart';
import 'package:peerlink/ui/screens/chat_screen_view.dart';
import 'package:peerlink/features/notifications/application/notification_mute_preferences.dart';
import 'package:peerlink/ui/performance/ui_performance_telemetry.dart';

class ChatScreen extends StatefulWidget {
  final Chat chat;
  final ChatController controller;
  final PresenceService presenceService;
  final AvatarService avatarService;
  final PeerProfileReadApi peerProfile;
  final NotificationMutePreferences? notificationMutes;
  final UiPerformanceTelemetry? performanceTelemetry;

  const ChatScreen({
    super.key,
    required this.chat,
    required this.controller,
    required this.presenceService,
    required this.avatarService,
    required this.peerProfile,
    this.notificationMutes,
    this.performanceTelemetry,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  static const int _maxFileSize = 1024 * 1024 * 1024; // 1 GB
  static const double _backSwipeMinDistance = 88;
  static const double _backSwipeFastMinDistance = 48;
  static const double _backSwipeDirectionRatio = 1.15;
  static const double _backSwipeVelocity = 650;

  final TextEditingController textCtrl = TextEditingController();
  final ChatScreenAudioActions _audioActions = ChatScreenAudioActions();
  final ChatScreenMediaActions _mediaActions = const ChatScreenMediaActions();
  final ChatScreenActions _screenActions = const ChatScreenActions();
  final ChatReportActions _reportActions = const ChatReportActions();
  final ChatForwardService _forwardService = const ChatForwardService();
  late final ChatScreenBackSwipeCoordinator _backSwipeCoordinator;
  late final ChatScreenComposerCoordinator _composerCoordinator;
  late final ChatScreenScrollCoordinator _scrollCoordinator;
  late final ChatScreenLifecycle _lifecycle;
  late final ChatScreenPresenter _presenter;
  late final ChatMessageFeedReadModel _messageFeed;
  final ValueNotifier<int> _chromeRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _composerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _messageViewportRevision = ValueNotifier<int>(0);

  ChatConnectionStatus _status = ChatConnectionStatus.disconnected;
  String? _connectError;
  double _lastKeyboardInset = 0;
  late final UiPerformanceScreenSession _performance;
  StreamSubscription<String>? _messagePerformanceSubscription;
  StreamSubscription<String>? _profileSubscription;
  final GlobalKey _unreadDividerKey = GlobalKey();
  final Map<String, GlobalKey> _messageKeys = <String, GlobalKey>{};
  bool get _isGroupChat => widget.chat.isGroup;
  bool get _isGroupOwner =>
      _isGroupChat && widget.chat.ownerPeerId == widget.controller.localPeerId;
  bool get _canManageGroupParticipants =>
      widget.chat.canManageParticipants(widget.controller.localPeerId);
  bool get _isCurrentUserInGroup =>
      !_isGroupChat ||
      widget.chat.memberPeerIds.contains(widget.controller.localPeerId);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _performance =
        (widget.performanceTelemetry ?? UiPerformanceTelemetry(enabled: false))
            .openScreen('chat');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _performance.markFirstUsefulFrame();
    });
    final draft = widget.controller.drafts.read(widget.chat.peerId);
    textCtrl.text = draft.text;
    textCtrl.addListener(_handleDraftChanged);
    _backSwipeCoordinator = ChatScreenBackSwipeCoordinator(
      dismissKeyboardIfInputEmpty: _dismissKeyboardIfInputEmpty,
      pop: () => Navigator.maybePop(context),
    );
    _scrollCoordinator = ChatScreenScrollCoordinator(
      unreadDividerKey: _unreadDividerKey,
      chat: () => widget.chat,
      controller: () => widget.controller,
      context: () => context,
      isMounted: () => mounted,
      refresh: _refreshMessageViewport,
      messageKeyFor: _messageKeyFor,
      isInitialUnreadAnchor: _isInitialUnreadAnchor,
      showPlaceholder: _showPlaceholder,
    );
    _composerCoordinator = ChatScreenComposerCoordinator(
      textController: textCtrl,
      audioActions: _audioActions,
      mediaActions: _mediaActions,
      controller: () => widget.controller,
      chat: () => widget.chat,
      context: () => context,
      isMounted: () => mounted,
      refresh: _refreshComposer,
      scrollCoordinator: _scrollCoordinator,
      maxFileSize: _maxFileSize,
      isGroupChat: () => _isGroupChat,
      isCurrentUserInGroup: () => _isCurrentUserInGroup,
      showPlaceholder: _showPlaceholder,
    );
    _composerCoordinator.replyToMessage = draft.replyTo;
    _profileSubscription = widget.peerProfile.updatesStream.listen((peerId) {
      if (mounted &&
          (peerId == widget.chat.peerId ||
              widget.chat.memberPeerIds.contains(peerId))) {
        _refreshMessageViewport();
        _refreshChrome();
      }
    });
    _presenter = ChatScreenPresenter(
      peerProfile: widget.peerProfile,
      chat: () => widget.chat,
      controller: () => widget.controller,
      presenceService: () => widget.presenceService,
      strings: () => context.strings,
      connectionStatus: () => _status,
      connectionError: () => _connectError,
      isGroupChat: () => _isGroupChat,
    );
    _status = widget.controller.connectionStatus(widget.chat.peerId);
    _connectError = widget.controller.connectionError(widget.chat.peerId);
    _messageFeed = ChatMessageFeedReadModel(
      chat: widget.chat,
      messageUpdates: widget.controller.messageUpdatesStream,
      isMessageVisible: (message) =>
          widget.controller.isMessageVisible(widget.chat, message),
    );
    _lifecycle = ChatScreenLifecycle(
      chat: () => widget.chat,
      controller: () => widget.controller,
      presenceService: () => widget.presenceService,
      avatarService: () => widget.avatarService,
      context: () => context,
      isMounted: () => mounted,
      refresh: _refreshChrome,
      onConnectionSnapshotChanged: _updateConnectionSnapshot,
      scrollCoordinator: _scrollCoordinator,
      isGroupChat: () => _isGroupChat,
    );
    _lifecycle.start();
    _messagePerformanceSubscription = widget.controller.messageUpdatesStream
        .where((peerId) => peerId == widget.chat.peerId)
        .listen((_) => _performance.markMessageEvent());
  }

  void _handleBackSwipePointerDown(PointerDownEvent event) {
    _backSwipeCoordinator.handlePointerDown(event);
  }

  void _handleBackSwipePointerMove(PointerEvent event) {
    _backSwipeCoordinator.handlePointerMove(event);
  }

  void _handleBackSwipePointerUp(PointerUpEvent event) {
    _backSwipeCoordinator.handlePointerUp(
      event,
      minDistance: _backSwipeMinDistance,
      fastMinDistance: _backSwipeFastMinDistance,
      directionRatio: _backSwipeDirectionRatio,
      minVelocity: _backSwipeVelocity,
    );
  }

  void _handleBackSwipePointerCancel(PointerCancelEvent event) {
    _backSwipeCoordinator.handlePointerCancel(event);
  }

  void _handleDraftChanged() {
    _composerCoordinator.handleDraftChanged();
  }

  Future<void> _handleVoicePressed() {
    return _audioActions.handleVoicePressed(
      context: context,
      isMounted: () => mounted,
      refresh: _refreshState,
    );
  }

  GlobalKey _messageKeyFor(String messageId) {
    return _messageKeys.putIfAbsent(messageId, GlobalKey.new);
  }

  bool _isInitialUnreadAnchor(Message message) {
    return widget.controller.isInitialUnreadAnchor(message);
  }

  void _handleSendPressed() {
    _composerCoordinator.handleSendPressed();
  }

  void _setReplyTarget(Message message) {
    _composerCoordinator.setReplyTarget(message);
  }

  void _clearReplyTarget() {
    _composerCoordinator.clearReplyTarget();
  }

  void _handlePickFilePressed() {
    unawaited(_showAttachMenu());
  }

  Future<void> _startCall() async {
    if (_isGroupChat) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.groupCallsUnsupported)),
      );
      return;
    }
    try {
      await widget.controller.startCall(widget.chat.peerId);
    } catch (e) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.startCallError(e))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;

    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(kToolbarHeight),
        child: ValueListenableBuilder<int>(
          valueListenable: _chromeRevision,
          builder: (context, _, _) => ChatScreenAppBar(
            chat: widget.chat,
            displayName: widget.chat.isGroup
                ? widget.chat.name
                : widget.peerProfile
                      .readForPeer(widget.chat.peerId)
                      .preferredDisplayName,
            avatarService: widget.avatarService,
            isGroupChat: _isGroupChat,
            isGroupOwner: _isGroupOwner,
            canManageParticipants: _canManageGroupParticipants,
            canAddChatContact: _presenter.canAddChatContact,
            isBlocked: widget.controller.isPeerBlocked(widget.chat.peerId),
            subtitle: _isGroupChat
                ? strings.groupMembers(widget.chat.memberPeerIds.length)
                : _presenter.statusLabel(),
            onProfilePressed: _isGroupChat
                ? _openGroupInfo
                : () => _openPeerProfile(widget.chat.peerId),
            onCallPressed: _isGroupChat
                ? null
                : () {
                    unawaited(_startCall());
                  },
            onAddContactPressed: _showAddContactDialog,
            onAddParticipantsPressed: _showAddParticipantsSheet,
            onAdministratorsPressed: _showAdministratorsSheet,
            onRemoveParticipantsPressed: _showRemoveParticipantsSheet,
            onRenameGroupPressed: _showRenameGroupDialog,
            onSetAvatarPressed: _pickAndSetGroupAvatar,
            onBlockUserPressed: _confirmBlockUser,
            onUnblockUserPressed: _unblockUser,
            onReportUserPressed: _reportUser,
            onDeleteChatPressed: _confirmDeleteChat,
          ),
        ),
      ),
      body: AnimatedPadding(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.only(bottom: keyboardInset),
        child: Column(
          children: [
            Expanded(
              child: ValueListenableBuilder<List<String>>(
                valueListenable: _messageFeed.orderedMessageIds,
                builder: (context, messageIds, _) =>
                    ValueListenableBuilder<int>(
                      valueListenable: _messageViewportRevision,
                      builder: (context, _, _) => ChatScreenMessageList(
                        theme: Theme.of(context),
                        strings: strings,
                        scrollController: _scrollCoordinator.scrollController,
                        messageIds: messageIds,
                        messageForId: _messageFeed.messageForId,
                        showReplyPreviewFor: (message) => !widget.controller
                            .isPeerBlocked(message.replyToSenderPeerId ?? ''),
                        initialPositionApplied:
                            _scrollCoordinator.initialPositionApplied,
                        isLoadingMore: _scrollCoordinator.isLoadingMore,
                        hasMoreMessages: widget.chat.hasMoreMessages,
                        lastLoadedOlderCount:
                            _scrollCoordinator.lastLoadedOlderCount,
                        unreadDividerMessageId:
                            _scrollCoordinator.unreadDividerMessageId,
                        highlightedMessageId:
                            _scrollCoordinator.highlightedMessageId,
                        unreadDividerKey: _unreadDividerKey,
                        messageKeyFor: _messageKeyFor,
                        onListRebuilt: _performance.recordListRebuild,
                        onMessageRowPainted: () {
                          _performance.markMessageRowPainted();
                          _scrollCoordinator.scheduleVisibleReadCheck();
                        },
                        onPointerDown: _handleBackSwipePointerDown,
                        onPointerMove: _handleBackSwipePointerMove,
                        onPointerUp: _handleBackSwipePointerUp,
                        onPointerCancel: _handleBackSwipePointerCancel,
                        onScrollNotification:
                            _handleMessageListScrollNotification,
                        onScrollToBottomPressed: () {
                          unawaited(
                            _scrollCoordinator.handleScrollToBottomPressed(),
                          );
                        },
                        senderLabelFor: _presenter.senderLabelFor,
                        replySenderLabelFor:
                            _presenter.replySenderLabelForPreview,
                        onReplySwipeFor: (message) =>
                            () => _setReplyTarget(message),
                        onReplyTapFor: (message) =>
                            message.replyToMessageId == null
                            ? null
                            : () {
                                unawaited(
                                  _scrollCoordinator.jumpToMessage(
                                    message.replyToMessageId!,
                                  ),
                                );
                              },
                        onTapFor: (message) =>
                            message.kind == MessageKind.file && !message.isAudio
                            ? () {
                                _handleFileTap(message);
                              }
                            : null,
                        onLongPressFor: (message) =>
                            message.isActiveOutgoingTransfer ||
                                !message.isQueuedOutgoingTransfer
                            ? () {
                                _confirmDeleteMessage(message);
                              }
                            : null,
                        onQueueCancelFor: (message) =>
                            message.isQueuedOutgoingTransfer
                            ? () {
                                unawaited(
                                  widget.controller.cancelFileTransfer(
                                    widget.chat.peerId,
                                    message.id,
                                  ),
                                );
                              }
                            : null,
                        showScrollToBottomButton:
                            _scrollCoordinator.showScrollToBottomButton,
                      ),
                    ),
              ),
            ),
            SafeArea(
              top: false,
              minimum: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: ValueListenableBuilder<int>(
                valueListenable: _composerRevision,
                builder: (context, _, _) =>
                    RepaintBoundary(child: _buildComposer()),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _dismissKeyboardIfInputEmpty() {
    if (textCtrl.text.trim().isNotEmpty) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
  }

  @override
  void dispose() {
    developer.log(
      '[chat_ui] dispose unload peer=${widget.chat.peerId} '
      'messages=${widget.chat.messages.length} '
      'loaded=${widget.chat.messagesLoaded}',
      name: 'chat',
      level: 900,
    );
    unawaited(widget.controller.unloadChatMessages(widget.chat.peerId));
    WidgetsBinding.instance.removeObserver(this);
    _messagePerformanceSubscription?.cancel();
    _profileSubscription?.cancel();
    _performance.dispose();
    _messageFeed.dispose();
    _chromeRevision.dispose();
    _composerRevision.dispose();
    _messageViewportRevision.dispose();
    _scrollCoordinator.dispose();
    _lifecycle.dispose();
    widget.controller.drafts.write(
      widget.chat.peerId,
      ChatDraft(
        text: textCtrl.text,
        replyTo: _composerCoordinator.replyToMessage,
      ),
    );
    textCtrl.removeListener(_handleDraftChanged);
    textCtrl.dispose();
    unawaited(_audioActions.dispose());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scrollCoordinator.scheduleVisibleReadCheck();
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) {
      return;
    }

    final wasNearBottom = _scrollCoordinator.isNearBottom(threshold: 320);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
      final keyboardOpened = _lastKeyboardInset == 0 && keyboardInset > 0;
      _lastKeyboardInset = keyboardInset;
      if (keyboardOpened && wasNearBottom) {
        unawaited(_scrollCoordinator.jumpToBottomAfterLayout(settle: true));
      }
      setState(() {});
    });
  }

  bool _handleMessageListScrollNotification(ScrollNotification notification) {
    return _scrollCoordinator.handleMessageListScrollNotification(notification);
  }

  void _refreshState() {
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  void _refreshChrome() => _chromeRevision.value++;

  void _refreshComposer() => _composerRevision.value++;

  void _refreshMessageViewport() => _messageViewportRevision.value++;

  void _updateConnectionSnapshot(
    ChatConnectionStatus status,
    String? connectError,
  ) {
    if (!mounted) {
      return;
    }
    _status = status;
    _connectError = connectError;
    _refreshChrome();
  }

  Future<void> _confirmDeleteMessage(Message message) async {
    await _screenActions.confirmDeleteMessage(
      context: context,
      controller: widget.controller,
      chat: widget.chat,
      message: message,
      shortPeerId: _presenter.shortPeerId,
      showAddContactDialog: _showAddContactDialog,
      saveMediaToGallery: _saveMediaToGallery,
      forwardMessage: _forwardMessage,
      reportMessage: _reportMessage,
      removeMessage: _removeMessage,
    );
  }

  Future<void> _reportUser() async {
    await _reportActions.reportUser(
      context: context,
      chat: widget.chat,
      controller: widget.controller,
    );
  }

  Future<void> _reportMessage(Message message) async {
    await _reportActions.reportMessage(
      context: context,
      chat: widget.chat,
      controller: widget.controller,
      message: message,
    );
  }

  Future<void> _forwardMessage(Message message) async {
    final targets = _forwardService.targets(
      chats: widget.controller.getChatsSorted(),
      contacts: widget.controller.getContacts(),
    );
    if (targets.isEmpty) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.noForwardTargets)));
      return;
    }

    final target = await _screenActions.showForwardTargetSheet(
      context: context,
      targets: targets,
      displayNameFor: (peerId) =>
          widget.peerProfile.readForPeer(peerId).preferredDisplayName,
    );
    if (target == null) {
      return;
    }
    if (!mounted) {
      return;
    }
    unawaited(_forwardMessageToTarget(message, target));
  }

  Future<void> _forwardMessageToTarget(
    Message message,
    ChatForwardTarget target,
  ) async {
    await Future<void>.delayed(const Duration(milliseconds: 320));
    if (!mounted) {
      return;
    }

    try {
      if (!target.isGroup) {
        await widget.controller.createDirectChat(
          peerId: target.peerId,
          name: target.name,
        );
      }
      await _forwardService.forward(
        message: message,
        target: target,
        sendMessage: (peerId, text) =>
            widget.controller.sendMessage(peerId, text),
        sendFile:
            (
              peerId, {
              required fileName,
              fileBytes,
              filePath,
              fileSizeBytes,
              mimeType,
            }) => widget.controller.sendFile(
              peerId,
              fileName: fileName,
              fileBytes: fileBytes,
              filePath: filePath,
              fileSizeBytes: fileSizeBytes,
              mimeType: mimeType,
            ),
        ensureLocalMedia: _ensureForwardSourceMedia,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.forwarded)));
    } catch (error, stackTrace) {
      developer.log(
        'forward failed messageId=${message.id} error=$error',
        name: 'chat',
        stackTrace: stackTrace,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.forwardFailed(error))),
      );
    }
  }

  Future<String?> _ensureForwardSourceMedia(Message message) async {
    final access = LocalMediaScope.maybeOf(context);
    final path = message.localFilePath?.trim();
    if (path != null && path.isNotEmpty && await File(path).exists()) {
      return access == null ? path : await access.openMedia(path);
    }
    final transferId = message.transferId ?? '';
    if (transferId.startsWith('grpblob:')) {
      return widget.controller.restoreGroupBlobMedia(message);
    }
    if (transferId.startsWith('dirblob:')) {
      return widget.controller.restoreDirectBlobMedia(message);
    }
    return null;
  }

  Future<void> _showAddContactDialog(String peerId) async {
    await _screenActions.showAddContactDialog(
      context: context,
      controller: widget.controller,
      peerId: peerId,
    );
  }

  Future<void> _openPeerProfile(String peerId) async {
    final normalizedPeerId = peerId.trim();
    if (normalizedPeerId.isEmpty) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PeerProfileScreen(
          peerId: normalizedPeerId,
          profile: widget.peerProfile,
          avatarService: widget.avatarService,
          notificationMutes: widget.notificationMutes,
          onAddContact: _showAddContactDialog,
        ),
      ),
    );
    if (mounted) {
      _refreshState();
    }
  }

  Future<void> _openGroupInfo() async {
    if (!_isGroupChat) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => GroupInfoScreen(
          chat: widget.chat,
          peerProfile: widget.peerProfile,
          avatarService: widget.avatarService,
          notificationMutes: widget.notificationMutes,
          onParticipantPressed: _openPeerProfile,
          canManageParticipants: _canManageGroupParticipants,
          localPeerId: widget.controller.localPeerId,
          onAddParticipantsPressed: _showAddParticipantsSheet,
          onRemoveParticipantPressed: _removeGroupParticipant,
          readKeyDelivery: () =>
              widget.controller.groupKeyDeliveryProgress(widget.chat.peerId),
          groupUpdates: widget.controller.messageUpdatesStream,
          onRotateKey: () =>
              widget.controller.manuallyRotateGroupKey(widget.chat.peerId),
        ),
      ),
    );
  }

  Future<void> _showAddParticipantsSheet() async {
    if (!_isGroupChat || !_canManageGroupParticipants) {
      return;
    }
    await _screenActions.showAddParticipantsSheet(
      context: context,
      controller: widget.controller,
      chat: widget.chat,
    );
    _refreshState();
  }

  Future<void> _showAdministratorsSheet() async {
    if (!_isGroupChat || !_isGroupOwner) return;
    final selected = widget.chat.adminPeerIds.toSet();
    final memberIds =
        widget.chat.memberPeerIds
            .where((peerId) => peerId != widget.chat.ownerPeerId?.trim())
            .toSet()
            .toList(growable: false)
          ..sort((left, right) {
            final leftAdmin = selected.contains(left);
            final rightAdmin = selected.contains(right);
            if (leftAdmin != rightAdmin) return leftAdmin ? -1 : 1;
            return widget.peerProfile
                .readForPeer(left)
                .preferredDisplayName
                .compareTo(
                  widget.peerProfile.readForPeer(right).preferredDisplayName,
                );
          });
    final result = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) {
          final sortedMemberIds = memberIds.toList(growable: false)
            ..sort((left, right) {
              final leftAdmin = selected.contains(left);
              final rightAdmin = selected.contains(right);
              if (leftAdmin != rightAdmin) return leftAdmin ? -1 : 1;
              return widget.peerProfile
                  .readForPeer(left)
                  .preferredDisplayName
                  .compareTo(
                    widget.peerProfile.readForPeer(right).preferredDisplayName,
                  );
            });
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    context.strings.administrators,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  Flexible(
                    child: ListView.builder(
                      itemCount: sortedMemberIds.length,
                      itemBuilder: (context, index) {
                        final peerId = sortedMemberIds[index];
                        return CheckboxListTile(
                          key: ValueKey<String>('group-admin-$peerId'),
                          value: selected.contains(peerId),
                          title: Text(
                            widget.peerProfile
                                .readForPeer(peerId)
                                .preferredDisplayName,
                          ),
                          onChanged: (value) => setSheetState(() {
                            if (value == true) {
                              selected.add(peerId);
                            } else {
                              selected.remove(peerId);
                            }
                          }),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () => Navigator.pop(
                        context,
                        selected.toList(growable: false),
                      ),
                      child: Text(context.strings.save),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (result == null) return;
    await widget.controller.setGroupAdministrators(
      groupId: widget.chat.peerId,
      administratorPeerIds: result,
    );
    if (mounted) _refreshState();
  }

  Future<void> _removeGroupParticipant(String peerId) async {
    if (!_isGroupChat || !_canManageGroupParticipants) {
      return;
    }
    await widget.controller.removeGroupParticipants(
      groupId: widget.chat.peerId,
      participantPeerIds: <String>[peerId],
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.strings.participantsRemoved)),
    );
    _refreshState();
  }

  Future<void> _showRenameGroupDialog() async {
    if (!_isGroupChat || !_isGroupOwner) {
      return;
    }
    await _screenActions.showRenameGroupDialog(
      context: context,
      controller: widget.controller,
      chat: widget.chat,
    );
    _refreshState();
  }

  Future<void> _showRemoveParticipantsSheet() async {
    if (!_isGroupChat || !_canManageGroupParticipants) {
      return;
    }
    await _screenActions.showRemoveParticipantsSheet(
      context: context,
      controller: widget.controller,
      chat: widget.chat,
      shortPeerId: _presenter.shortPeerId,
    );
    _refreshState();
  }

  Future<void> _handleFileTap(Message message) async {
    try {
      await _mediaActions.handleFileTap(
        context: context,
        chat: widget.chat,
        controller: widget.controller,
        message: message,
      );
    } catch (error, stackTrace) {
      developer.log(
        'file tap failed messageId=${message.id} error=$error',
        name: 'chat',
        stackTrace: stackTrace,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.downloadError)));
    }
  }

  Future<void> _confirmDeleteChat() async {
    await _screenActions.confirmDeleteChat(
      context: context,
      controller: widget.controller,
      chat: widget.chat,
      isGroupOwner: _isGroupOwner,
    );
  }

  Future<void> _confirmBlockUser() async {
    await _screenActions.confirmBlockUser(
      context: context,
      controller: widget.controller,
      chat: widget.chat,
    );
    _messageFeed.refreshVisibility();
    _refreshState();
  }

  Future<void> _unblockUser() async {
    await widget.controller.unblockPeer(widget.chat.peerId);
    _messageFeed.refreshVisibility();
    _refreshState();
  }

  Future<void> _showAttachMenu() async {
    final action = await _screenActions.showAttachMenu(context: context);
    if (action == ChatAttachAction.gallery) {
      await _pickAndSendGalleryMedia();
      return;
    }
    if (action == ChatAttachAction.paste) {
      await _pasteFromClipboard();
      return;
    }
  }

  void _showPlaceholder(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _removeMessage(String peerId, String messageId) async {
    await widget.controller.deleteMessage(peerId, messageId);
  }

  Future<void> _pickAndSendGalleryMedia() async {
    await _composerCoordinator.pickAndSendGalleryMedia();
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (!mounted) {
      return;
    }
    if (text == null || text.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.clipboardEmpty)));
      return;
    }
    final current = textCtrl.value;
    final selection = current.selection;
    final start = selection.isValid ? selection.start : current.text.length;
    final end = selection.isValid ? selection.end : current.text.length;
    final normalizedStart = start < 0 ? current.text.length : start;
    final normalizedEnd = end < 0 ? current.text.length : end;
    final newText = current.text.replaceRange(
      normalizedStart,
      normalizedEnd,
      text,
    );
    final offset = normalizedStart + text.length;
    textCtrl.value = current.copyWith(
      text: newText,
      selection: TextSelection.collapsed(offset: offset),
      composing: TextRange.empty,
    );
  }

  Future<void> _saveMediaToGallery(Message message) async {
    try {
      await _mediaActions.saveMediaToGallery(
        context: context,
        chat: widget.chat,
        controller: widget.controller,
        message: message,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.savedToGallery)));
    } catch (error, stackTrace) {
      developer.log(
        'save media failed messageId=${message.id} error=$error',
        name: 'chat',
        stackTrace: stackTrace,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.saveMediaError(error))),
      );
    }
  }

  Widget _buildComposer() {
    final target = _composerCoordinator.replyToMessage;
    final visibleReply =
        target != null &&
        !widget.controller.isPeerBlocked(
          _isGroupChat
              ? (target.senderPeerId ?? target.peerId)
              : widget.chat.peerId,
        );
    return ChatComposer(
      textController: textCtrl,
      isSendingText: _composerCoordinator.isSendingText,
      isRecordingVoice: _audioActions.isRecordingVoice,
      hasStoppedRecording: _audioActions.hasStoppedRecording,
      recordingDuration: _audioActions.recordingDuration,
      replySenderLabel: !visibleReply
          ? null
          : _presenter.replySenderLabelFor(
              _composerCoordinator.replyToMessage!,
            ),
      replyTextPreview: !visibleReply
          ? null
          : _presenter.replyPreviewFor(_composerCoordinator.replyToMessage!),
      onAttachPressed: _handlePickFilePressed,
      onVoicePressed: _handleVoicePressed,
      onSendPressed: _handleSendPressed,
      onCancelReply: _clearReplyTarget,
    );
  }

  Future<void> _pickAndSetGroupAvatar() async {
    if (!_isGroupOwner || !_isGroupChat) {
      return;
    }
    await _screenActions.pickAndSetGroupAvatar(
      context: context,
      controller: widget.controller,
      groupId: widget.chat.peerId,
      selectedFileNameFallback: widget.chat.name,
      refresh: _refreshState,
    );
  }
}
