// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../app/calls/app_call_coordinator.dart';
import '../app/composition/app_dependencies.dart';
import '../app/deep_links/app_deep_link_coordinator.dart';
import '../app/invites/invite_flow_coordinator.dart';
import '../app/lifecycle/app_lifecycle_coordinator.dart';
import '../app/push/app_push_coordinator.dart';
import '../core/calls/call_models.dart';
import '../core/firebase/firebase_push_payload.dart';
import '../core/node/node_capability_apis.dart';
import '../core/notification/notification_service.dart';
import '../features/invites/infrastructure/android_install_referrer_service.dart';
import '../features/calls/platform/android_call_notification_service.dart';
import '../features/calls/platform/ios_callkit_service.dart';
import '../core/runtime/peer_access_control_service.dart';
import 'screens/account_restricted_screen.dart';
import 'screens/contacts_screen.dart';
import 'screens/call_screen.dart';
import 'screens/chats_screen.dart';
import 'screens/chat_screen.dart';
import 'screens/calls_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/terms_gate_screen.dart';
import 'localization/app_strings.dart';
import 'state/chat_controller.dart';
import 'state/calls_controller.dart';
import 'state/contacts_controller.dart';
import 'state/app_restriction_controller.dart';
import 'state/presence_service.dart';
import 'state/settings_controller.dart';
import 'state/ui_app_controller.dart';
import 'widgets/unread_messages_navigation_destination.dart';

import '../app/composition/app_local_dependencies.dart';
import '../app/runtime/runtime_binding.dart';
import '../features/profile/application/avatar_service.dart';
import '../features/invites/application/invite_api.dart';
import '../features/invites/application/pending_invite_store.dart';
import '../core/runtime/self_hosted_deploy_service.dart';
import '../core/firebase/firebase_messaging_service.dart';
import '../features/profile/application/profile_metadata_api.dart';
import '../features/profile/application/peer_profile_read_model.dart';
import '../features/notifications/application/notification_mute_preferences.dart';

class UiApp extends StatefulWidget {
  final AppBaseDependencies base;
  final AppLocalDependencies local;
  final RuntimeBinding runtime;
  final ValueNotifier<int>? selectedTab;

  const UiApp({
    super.key,
    required this.base,
    required this.local,
    required this.runtime,
    this.selectedTab,
  });

  @override
  State<UiApp> createState() => _UiAppState();
}

class _UiAppState extends State<UiApp> with WidgetsBindingObserver {
  int index = 1;
  late final ChatController _chatController;
  late final CallsController _callsController;
  late final ContactsController _contactsController;
  late final SettingsController _settingsController;
  late final SelfHostedDeployService _selfHostedDeployService;
  late final AvatarService _avatarService;
  late final ProfileMetadataApi _profileMetadata;
  late final PeerProfileReadApi _peerProfile;
  late final NotificationMutePreferences _notificationMutes;
  late final InviteApi _inviteApi;
  late final PendingInviteStore _pendingInviteStore;
  late final PresenceService _presenceService;
  late final UiAppController _appController;
  AppCallCoordinator? _callCoordinator;
  AppDeepLinkCoordinator? _deepLinkCoordinator;
  late final InviteFlowCoordinator _inviteFlowCoordinator;
  AppLifecycleCoordinator? _lifecycleCoordinator;
  AppPushCoordinator? _pushCoordinator;
  late final AppRestrictionController _restrictionController;
  late final PeerAccessControlService _accessControl;
  CallState _callState = CallState.idle;
  Route<void>? _callRoute;
  int _callRouteRevision = 0;
  String? _androidCallWindowId;
  Future<void>? _androidCallWindowClosing;
  String? _lastCallUiPresentedAckCallId;
  int _callsRefreshVersion = 0;
  StreamSubscription<String>? _callerNameSubscription;

  @override
  void initState() {
    super.initState();
    index = widget.selectedTab?.value ?? index;
    widget.selectedTab?.addListener(_syncSelectedTab);
    WidgetsBinding.instance.addObserver(this);
    AppFileLogger.log('[ui] UiApp.initState');
    final ui = widget.local.ui;
    _chatController = ui.chatController;
    _callsController = ui.callsController;
    _contactsController = ui.contactsController;
    _contactsController.addListener(_syncAndroidCallerNames);
    unawaited(_syncAndroidCallerNames());
    _settingsController = ui.settingsController;
    _restrictionController = ui.restrictionController;
    _selfHostedDeployService = ui.selfHostedDeployService;
    _avatarService = ui.avatarService;
    _profileMetadata = ui.profileMetadataService;
    _peerProfile = ui.peerProfileReadService;
    _callerNameSubscription = _peerProfile.updatesStream.listen((_) {
      unawaited(
        _syncAndroidCallerNames().catchError((Object error, StackTrace stack) {
          AppFileLogger.log(
            '[names] native cache sync failed',
            error: error,
            stackTrace: stack,
          );
        }),
      );
    });
    _notificationMutes = ui.notificationMutePreferences;
    _inviteApi = ui.inviteApi;
    _pendingInviteStore = ui.pendingInviteStore;
    _presenceService = ui.presenceService;
    _appController = ui.appController;
    _accessControl = ui.accessControl;
    ui.badgeCoordinator.setForeground(
      WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    );
    _inviteFlowCoordinator = InviteFlowCoordinator(
      localPeerId: widget.local.identity.peerId,
      verifyIdentity: (bundle, {required expectedPeerId}) => widget
          .local
          .identity
          .trustPeerIdentityBundleV3(bundle, expectedPeerId: expectedPeerId),
      ensureInitialServerConfig:
          _settingsController.ensureInitialServerConfigForInvite,
      mergeServers: (config) => _settingsController.importServerConfigPayload(
        config,
        mode: ServerConfigImportMode.merge,
      ),
      upsertContact: ({required peerId, username}) => _contactsController
          .upsertInviteContact(peerId: peerId, username: username),
      ensureDirectChat: ({required peerId, required name}) =>
          _chatController.createDirectChat(peerId: peerId, name: name),
      openChat: _openInviteChat,
      localIdentityBundle: widget.local.identity.identityBundleV3Json,
      signInviteManifest: widget.local.identity.signInviteManifest,
      localUsername: () => _settingsController.inviteUsername,
      currentServerConfig:
          _settingsController.currentConfiguredServerConfigPayload,
      inviteApi: _inviteApi,
      syncLocalProfileToPeer: (peerId) async {
        await _settingsController.sendInviteUsernameToPeer(peerId);
        await _avatarService.sendLocalAvatarToPeer(peerId);
      },
      pendingInviteStore: _pendingInviteStore,
    );
    widget.runtime.addListener(_onRuntimeChanged);
    _onRuntimeChanged();
  }

  void _onRuntimeChanged() {
    if (!mounted) return;
    if (widget.runtime.isBound && _pushCoordinator == null) {
      _attachRuntime();
    }
    setState(() {});
  }

  void _attachRuntime() {
    final ui = widget.local.ui;
    final runtime = widget.runtime.dependencies!;
    ui.moderationLifecycleService.start();
    ui.profileMetadataService.synchronizeGroupPeers();
    unawaited(
      ui.avatarService.attachNetwork().catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppFileLogger.log(
          "Avatar runtime attachment failed",
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    _pushCoordinator = AppPushCoordinator(
      calls: widget.local.calls,
      messageSync: runtime.backgroundMessageSync,
      onGroupMembersUpdate: (payload, {String? sourcePeerId}) {
        return _chatController.applyGroupMembersUpdateFromPush(
          payload,
          sourcePeerId: sourcePeerId,
        );
      },
      onModerationPolicy: (snapshot, {required source}) async {
        if (!mounted) {
          return;
        }
        await _restrictionController.applyPolicyFromPush(
          snapshot,
          callState: widget.local.calls.callState,
        );
        if (mounted) {
          setState(() {});
        }
      },
      shouldDropExternalInteraction: (label) {
        return !mounted || _shouldDropExternalInteraction(label);
      },
      shouldDropOpenedPush: _shouldDropOpenedPush,
      refreshMissedCallsBadge: _refreshMissedCallsBadge,
      refreshDurableBadge: ui.badgeCoordinator.refreshDurableCounts,
      reconcileGroupMessages: _chatController.reconcileGroupMessages,
      drainGroupKeyAcknowledgements:
          _chatController.drainGroupKeyAcknowledgements,
      refreshGroupKeyProjection: _chatController.refreshGroupKeyProjection,
      syncCallRoute: _syncCallRoute,
      canHandleExternalInteraction: () {
        return mounted &&
            _restrictionController.gate.canHandleExternalInteraction;
      },
      showCallsTab: () {
        if (!mounted) {
          return;
        }
        setState(() {
          index = 2;
        });
      },
      showChatsTab: () {
        if (!mounted) {
          return;
        }
        setState(() {
          index = 1;
        });
      },
      openChatFromPush: _openChatFromPush,
    );
    _pushCoordinator!.register();
    _callState = widget.local.calls.callState;
    _callCoordinator = AppCallCoordinator(
      calls: widget.local.calls,
      canHandleExternalInteraction: () {
        return mounted &&
            _restrictionController.gate.canHandleExternalInteraction;
      },
      recordCall: _appController.recordCall,
      androidCallNotifications: ui.androidCallNotifications,
      incomingCallerName: (peerId) => ui.contactsRepository.displayNames
          .displayNameFor(peerId, compact: false),
      onIncomingCallHandled: defaultTargetPlatform == TargetPlatform.android
          ? ui.callLogRepository.markIncomingPushHandled
          : null,
      isIncomingCallEnded: defaultTargetPlatform == TargetPlatform.android
          ? ui.callLogRepository.isIncomingPushEnded
          : null,
      isIncomingCallDeclined: defaultTargetPlatform == TargetPlatform.android
          ? ui.callLogRepository.isIncomingPushDeclined
          : null,
      androidNotificationDeclines: ui.androidCallDeclines,
      declineStoredIncomingCall: runtime.declineIncomingCallNotification,
      syncCallRoute: _syncCallRoute,
      refreshMissedCallsBadge: _refreshMissedCallsBadge,
      showCallsTab: () {
        if (!mounted) {
          return;
        }
        setState(() {
          index = 2;
        });
      },
      onCallStateChanged: (state) {
        _callState = state;
      },
      onHistoryChanged: () {
        if (!mounted) {
          return;
        }
        setState(() {
          _callsRefreshVersion++;
        });
      },
      showError: (error) {
        if (!mounted) {
          return;
        }
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error)));
      },
    );
    _callCoordinator!.start();
    _lifecycleCoordinator = AppLifecycleCoordinator(
      chatStorageActivity: widget.runtime.dependencies!.chatStorageActivity,
      refreshRestrictionStatus: _refreshRestrictionStatus,
      retryModerationReports: ui.moderationLifecycleService.handleAppResumed,
      retryPendingInvite: _resumePendingInvite,
      retryPendingCallDeclines: () async {
        await widget.runtime.dependencies!.network.recoverPendingCallDeclines(
          reason: 'resume',
        );
      },
      messageSync: widget.runtime.dependencies!.backgroundMessageSync,
    );
    _deepLinkCoordinator = AppDeepLinkCoordinator(
      calls: widget.local.calls,
      identity: widget.local.identity,
      settingsController: _settingsController,
      contactsController: _contactsController,
      restrictionController: _restrictionController,
      syncCallRoute: _syncCallRoute,
      refreshMissedCallsBadge: _refreshMissedCallsBadge,
      showContactsTab: () => _selectTab(0),
      showCallsTab: () => _selectTab(2),
      showSettingsTab: () => _selectTab(3),
      openPersistedChat: _openPersistedNotificationChat,
      onServerSettingsMerged: () {
        _showSnackBar(context.strings.serverSettingsMerged);
      },
      onAccountPairingRequestSent: () {
        _showSnackBar(context.strings.accountPairingRequestSent);
      },
      onContactAdded: (displayName) {
        _showSnackBar(context.strings.contactAdded(displayName));
      },
      onError: _showSnackBar,
      inviteFlowCoordinator: _inviteFlowCoordinator,
    );
    _deepLinkCoordinator!.start();
    unawaited(_refreshMissedCallsBadge(markSeen: false));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      unawaited(_settingsController.initialize());
      unawaited(_restoreDeferredAndroidInvite());
      unawaited(_refreshRestrictionStatus(reason: 'startup'));
      unawaited(_deepLinkCoordinator!.handleInitial());
      unawaited(_syncCallRoute(_callState));
      unawaited(FirebaseMessagingService.consumePendingOpenedPushIfAny());
    });
  }

  bool _shouldDropOpenedPush(
    FirebasePushPayload payload, {
    required String source,
  }) {
    final peerId = payload.senderPeerId;
    if (peerId.isEmpty) {
      return false;
    }
    final decision = _accessControl.evaluateIncoming(
      peerId: peerId,
      type: payload.isCallPayload
          ? IncomingInteractionType.call
          : IncomingInteractionType.push,
    );
    if (decision == IncomingInteractionDecision.allow) {
      return false;
    }
    AppFileLogger.log(
      '[ui] push open dropped source=$source reason=${decision.name} '
      'type=${payload.type} from=$peerId',
      name: 'ui',
    );
    return true;
  }

  Future<void> _resumePendingInvite() async {
    await _settingsController.initialize();
    final result = await _inviteFlowCoordinator.resumePendingInvite();
    if (result?.isCompleted == true && mounted) {
      _showSnackBar(
        context.strings.contactAdded(
          _peerProfile.readForPeer(result!.peerId!).preferredDisplayName,
        ),
      );
    }
  }

  Future<void> _restoreDeferredAndroidInvite() async {
    await _settingsController.initialize();
    final token = await AndroidInstallReferrerService.instance
        .readInviteToken();
    if (token != null) {
      final existing = await _pendingInviteStore.load();
      if (existing == null) {
        await _pendingInviteStore.save(token);
      }
      await AndroidInstallReferrerService.instance.markInviteTokenHandled(
        token,
      );
    }
    await _resumePendingInvite();
  }

  @override
  void dispose() {
    widget.local.ui.badgeCoordinator.setForeground(false);
    widget.selectedTab?.removeListener(_syncSelectedTab);
    WidgetsBinding.instance.removeObserver(this);
    _contactsController.removeListener(_syncAndroidCallerNames);
    _callerNameSubscription?.cancel();
    widget.runtime.removeListener(_onRuntimeChanged);
    _pushCoordinator?.dispose();
    if (_deepLinkCoordinator != null) {
      unawaited(_deepLinkCoordinator!.dispose());
    }
    final route = _callRoute;
    unawaited(_closeAndroidCallWindow());
    if (route != null) {
      final navigator = Navigator.of(context, rootNavigator: true);
      navigator.removeRoute(route);
      _callRoute = null;
    }
    if (_callCoordinator != null) unawaited(_callCoordinator!.dispose());
    super.dispose();
  }

  void _syncSelectedTab() {
    final next = widget.selectedTab?.value;
    if (next == null || next == index || !mounted) return;
    setState(() => index = next);
  }

  void _setSelectedTab(int next) {
    if (widget.selectedTab != null) {
      widget.selectedTab!.value = next;
    }
    if (mounted && index != next) {
      setState(() => index = next);
    }
  }

  Future<void> _syncAndroidCallerNames() {
    final resolver = widget.local.ui.contactsRepository.displayNames;
    final names = <String, String>{
      for (final peerId in resolver.knownPeerIds)
        peerId: resolver.displayNameFor(peerId, compact: false),
    };
    return NotificationService.instance.syncAndroidCallerNames(names);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _callCoordinator?.reconcileIncomingCall();
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        unawaited(_syncCallRoute(widget.local.calls.callState));
      }
    }
    widget.local.ui.badgeCoordinator.setForeground(
      state == AppLifecycleState.resumed,
    );
    _lifecycleCoordinator?.handleLifecycleState(state);
  }

  @override
  Widget build(BuildContext context) {
    if (_restrictionController.gate.shouldShowTermsGate) {
      return TermsGateScreen(
        version: _settingsController.termsVersion,
        onAccept: _acceptCurrentTerms,
      );
    }
    if (_restrictionController.gate.shouldShowModerationGate) {
      return AccountRestrictedScreen(
        policy: _restrictionController.moderationPolicy,
        moderation: widget.local.moderation,
        onAppealSubmitted: _markModerationAppealSubmitted,
        onWarningContinued: _markModerationWarningAcknowledged,
      );
    }
    final screens = [
      ContactsScreen(
        isVisible: index == 0,
        controller: _chatController,
        contactsController: _contactsController,
        settingsController: _settingsController,
        presenceService: _presenceService,
        avatarService: _avatarService,
        peerProfile: _peerProfile,
        notificationMutes: _notificationMutes,
        performanceTelemetry: widget.local.ui.performanceTelemetry,
        createInviteUrl: _inviteFlowCoordinator.createInviteUrl,
      ),
      ChatsScreen(
        isVisible: index == 1,
        controller: _chatController,
        presenceService: _presenceService,
        avatarService: _avatarService,
        peerProfile: _peerProfile,
        notificationMutes: _notificationMutes,
        performanceTelemetry: widget.local.ui.performanceTelemetry,
      ),
      CallsScreen(
        isVisible: index == 2,
        calls: widget.local.calls,
        controller: _chatController,
        callsController: _callsController,
        contactsController: _contactsController,
        refreshVersion: _callsRefreshVersion,
        presenceService: _presenceService,
        avatarService: _avatarService,
        peerProfile: _peerProfile,
        notificationMutes: _notificationMutes,
        performanceTelemetry: widget.local.ui.performanceTelemetry,
        onHistoryChanged: _handleCallsHistoryChanged,
      ),
      SettingsScreen(
        isVisible: index == 3,
        controller: _settingsController,
        avatarService: _avatarService,
        profileMetadata: _profileMetadata,
        chatController: _chatController,
        selfHostedDeployService: _selfHostedDeployService,
        appearanceController: widget.base.appearanceController,
        localeController: widget.base.localeController,
        moderationPolicy: _restrictionController.moderationPolicy,
      ),
    ];
    final strings = context.strings;
    return Scaffold(
      body: IndexedStack(
        index: index,
        children: [
          for (var i = 0; i < screens.length; i++)
            HeroMode(enabled: i == index, child: screens[i]),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: index,
        height: 74,
        onDestinationSelected: (i) {
          _setSelectedTab(i);
          if (i == 2) {
            unawaited(_refreshMissedCallsBadge(markSeen: true));
          }
        },
        destinations: [
          NavigationDestination(
            icon: const Icon(Icons.people),
            label: strings.contacts,
          ),
          UnreadMessagesNavigationDestination(
            unreadMessagesCount:
                widget.local.ui.badgeCoordinator.unreadMessagesCountListenable,
            label: strings.chats,
          ),
          UnreadMessagesNavigationDestination(
            unreadMessagesCount:
                widget.local.ui.badgeCoordinator.missedCallsCountListenable,
            icon: Icons.call,
            label: strings.calls,
          ),
          NavigationDestination(
            icon: const Icon(Icons.settings),
            label: strings.settings,
          ),
        ],
      ),
    );
  }

  Future<void> _syncCallRoute(CallState state) async {
    final revision = ++_callRouteRevision;
    if (!mounted || !_restrictionController.gate.canHandleExternalInteraction) {
      await _closeAndroidCallWindow();
      return;
    }
    if (defaultTargetPlatform == TargetPlatform.iOS && state.isIncoming) {
      final systemOwnsPresentation = await IosCallkitService.instance
          .usesSystemIncomingPresentation(state);
      if (!mounted || revision != _callRouteRevision) return;
      final current = widget.local.calls.callState;
      if (current.callId != state.callId ||
          current.peerId != state.peerId ||
          current.phase != state.phase ||
          !_restrictionController.gate.canHandleExternalInteraction) {
        return;
      }
      if (systemOwnsPresentation) {
        // Only the native answer/decline surface while ringing.
        final route = _callRoute;
        if (route != null) {
          _callRoute = null;
          final navigator = Navigator.of(context, rootNavigator: true);
          if (route.isActive) navigator.removeRoute(route);
        }
        return;
      }
    }
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = _callRoute;
    final shouldAcknowledgeCallUiPresented =
        state.direction == CallDirection.incoming &&
        (state.phase == CallPhase.connecting ||
            state.phase == CallPhase.active);
    final normalizedCallId = (state.callId ?? '').trim();
    final canAckCurrentCall =
        shouldAcknowledgeCallUiPresented &&
        normalizedCallId.isNotEmpty &&
        normalizedCallId != _lastCallUiPresentedAckCallId;

    if (state.isBusy) {
      if (route != null) {
        _presentAndroidCallWindow(route, normalizedCallId);
        if (canAckCurrentCall) {
          _lastCallUiPresentedAckCallId = normalizedCallId;
          unawaited(
            IosCallkitService.instance.notifyCallUiPresented(state.callId),
          );
        }
        return;
      }
      final nextRoute = PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'active_call'),
        opaque: true,
        fullscreenDialog: true,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (context, animation, secondaryAnimation) {
          return PopScope(
            canPop: false,
            child: _GlobalCallScreen(
              calls: widget.local.calls,
              appController: _appController,
              contactsController: _contactsController,
            ),
          );
        },
      );

      _callRoute = nextRoute;
      navigator.push(nextRoute).whenComplete(() {
        if (identical(_callRoute, nextRoute)) {
          _callRoute = null;
          unawaited(_closeAndroidCallWindow());
        }
      });
      _presentAndroidCallWindow(nextRoute, normalizedCallId);
      if (canAckCurrentCall) {
        _lastCallUiPresentedAckCallId = normalizedCallId;
        unawaited(
          IosCallkitService.instance.notifyCallUiPresented(state.callId),
        );
      }
      return;
    }

    if (route != null) {
      final closing = _closeAndroidCallWindow();
      if (closing != null) {
        await closing;
        if (!mounted ||
            !identical(_callRoute, route) ||
            widget.local.calls.callState.isBusy) {
          return;
        }
      }
      try {
        navigator.removeRoute(route);
      } catch (_) {
        // Route may already be gone if the navigator was rebuilt.
      }
      _callRoute = null;
    }
    if (state.phase == CallPhase.idle) {
      _lastCallUiPresentedAckCallId = null;
    }
  }

  void _presentAndroidCallWindow(Route<void> route, String callId) {
    if (defaultTargetPlatform != TargetPlatform.android ||
        callId.isEmpty ||
        _androidCallWindowId == callId) {
      return;
    }
    _androidCallWindowId = callId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _androidCallWindowId != callId) return;
      final state = widget.local.calls.callState;
      if (!identical(_callRoute, route) ||
          !route.isCurrent ||
          !state.isBusy ||
          state.callId != callId) {
        _androidCallWindowId = null;
        return;
      }
      unawaited(_updateAndroidCallWindow(callId, visible: true));
    });
  }

  Future<void>? _closeAndroidCallWindow() {
    final callId = _androidCallWindowId;
    if (callId == null) return _androidCallWindowClosing;
    _androidCallWindowId = null;
    final closing = _updateAndroidCallWindow(callId, visible: false);
    _androidCallWindowClosing = closing;
    return closing.whenComplete(() {
      if (identical(_androidCallWindowClosing, closing)) {
        _androidCallWindowClosing = null;
      }
    });
  }

  Future<void> _updateAndroidCallWindow(
    String callId, {
    required bool visible,
  }) async {
    try {
      final updated = await const AndroidCallNotificationService()
          .updateCallWindow(callId, visible: visible);
      if (visible && !updated && _androidCallWindowId == callId) {
        _androidCallWindowId = null;
      }
    } catch (error) {
      if (visible && _androidCallWindowId == callId) {
        _androidCallWindowId = null;
      }
      AppFileLogger.log(
        '[call_window] native handoff failed (${error.runtimeType})',
      );
    }
  }

  Future<void> _refreshRestrictionStatus({required String reason}) async {
    final changed = await _restrictionController.refreshModerationStatus(
      reason: reason,
    );
    if (changed && mounted) {
      setState(() {});
    }
  }

  Future<void> _markModerationAppealSubmitted() async {
    await _restrictionController.markAppealSubmitted();
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  Future<void> _markModerationWarningAcknowledged() async {
    await _restrictionController.markWarningAcknowledged();
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  Future<void> _handleCallsHistoryChanged() async {
    await _refreshMissedCallsBadge(markSeen: index == 2);
  }

  void _selectTab(int nextIndex) {
    if (!mounted) {
      return;
    }
    _setSelectedTab(nextIndex);
  }

  void _openInviteChat(String peerId, String name) {
    if (!mounted) return;
    final chat = _chatController.openChat(peerId, name);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
          chat: chat,
          controller: _chatController,
          presenceService: _presenceService,
          avatarService: _avatarService,
          peerProfile: _peerProfile,
          notificationMutes: _notificationMutes,
          performanceTelemetry: widget.local.ui.performanceTelemetry,
        ),
      ),
    );
  }

  Future<void> _openChatFromPush(FirebasePushPayload payload) async {
    final peerId = payload.groupId.isNotEmpty
        ? payload.groupId
        : (payload.directPeerId.isNotEmpty
              ? payload.directPeerId
              : payload.senderPeerId);
    if (!mounted || peerId.isEmpty) {
      return;
    }
    final chat = _chatController.openChat(peerId, peerId);
    await _chatController.ensureChatLoaded(peerId);
    if (!mounted) {
      return;
    }
    _selectTab(1);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
          chat: chat,
          controller: _chatController,
          presenceService: _presenceService,
          avatarService: _avatarService,
          peerProfile: _peerProfile,
          notificationMutes: _notificationMutes,
          performanceTelemetry: widget.local.ui.performanceTelemetry,
        ),
      ),
    );
  }

  Future<void> _openPersistedNotificationChat(String chatId) async {
    if (!mounted || !_chatController.chats.containsKey(chatId)) {
      return;
    }
    final chat = _chatController.chats[chatId]!;
    await _chatController.ensureChatLoaded(chatId);
    if (!mounted) {
      return;
    }
    _selectTab(1);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
          chat: chat,
          controller: _chatController,
          presenceService: _presenceService,
          avatarService: _avatarService,
          peerProfile: _peerProfile,
          notificationMutes: _notificationMutes,
          performanceTelemetry: widget.local.ui.performanceTelemetry,
        ),
      ),
    );
  }

  void _showSnackBar(String text) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _refreshMissedCallsBadge({required bool markSeen}) async {
    await widget.local.ui.badgeCoordinator.refreshMissedCallsBadge(
      markSeen: markSeen,
    );
  }

  bool _shouldDropExternalInteraction(String label) {
    return _restrictionController.shouldDropExternalInteraction(label);
  }

  Future<void> _acceptCurrentTerms() async {
    await _restrictionController.acceptCurrentTerms();
    if (!mounted) {
      return;
    }
    setState(() {});
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.strings.termsAccepted)));
    unawaited(_deepLinkCoordinator!.handleInitial());
    unawaited(FirebaseMessagingService.consumePendingOpenedPushIfAny());
    unawaited(_syncCallRoute(_callState));
  }
}

class _GlobalCallScreen extends StatefulWidget {
  final CallsApi calls;
  final UiAppController appController;
  final ContactsController contactsController;

  const _GlobalCallScreen({
    required this.calls,
    required this.appController,
    required this.contactsController,
  });

  @override
  State<_GlobalCallScreen> createState() => _GlobalCallScreenState();
}

class _GlobalCallScreenState extends State<_GlobalCallScreen> {
  StreamSubscription<String>? _nameSubscription;
  late final StreamSubscription<CallState> _callStateSubscription;
  late final ValueNotifier<int> _dataBytesNotifier;
  late CallState _state;
  String? _lastRenderedContactName;

  @override
  void initState() {
    super.initState();
    _state = widget.calls.callState;
    widget.contactsController.loadIntoMemory();
    _lastRenderedContactName = _resolveContactName(_state.peerId);
    _dataBytesNotifier = ValueNotifier<int>(
      _state.bytesSent + _state.bytesReceived,
    );
    widget.contactsController.addListener(_handleContactsChanged);
    _nameSubscription = widget.appController.nameUpdatesStream.listen((peerId) {
      if (peerId == _state.peerId) _refreshContactName();
    });
    _callStateSubscription = widget.calls.callStateStream.listen((next) {
      _dataBytesNotifier.value = next.bytesSent + next.bytesReceived;
      final previousPeerId = _state.peerId;
      if (!_shouldRebuild(_state, next)) {
        _state = next;
        if (previousPeerId != next.peerId) {
          _refreshContactName();
        }
        return;
      }
      if (!mounted) {
        _state = next;
        return;
      }
      setState(() {
        _state = next;
        _lastRenderedContactName = _resolveContactName(next.peerId);
      });
    });
  }

  @override
  void dispose() {
    widget.contactsController.removeListener(_handleContactsChanged);
    _nameSubscription?.cancel();
    _callStateSubscription.cancel();
    _dataBytesNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CallScreen(
      calls: widget.calls,
      state: _state,
      contactName: _lastRenderedContactName!,
      dataBytesListenable: _dataBytesNotifier,
    );
  }

  void _handleContactsChanged() {
    _refreshContactName();
  }

  void _refreshContactName() {
    final nextContactName = _resolveContactName(_state.peerId);
    if (nextContactName == _lastRenderedContactName) {
      return;
    }
    if (!mounted) {
      _lastRenderedContactName = nextContactName;
      return;
    }
    setState(() {
      _lastRenderedContactName = nextContactName;
    });
  }

  bool _shouldRebuild(CallState previous, CallState next) {
    return previous.phase != next.phase ||
        previous.direction != next.direction ||
        previous.peerId != next.peerId ||
        previous.callId != next.callId ||
        previous.connectedAt != next.connectedAt ||
        previous.mediaType != next.mediaType ||
        previous.localVideoEnabled != next.localVideoEnabled ||
        previous.localVideoAvailable != next.localVideoAvailable ||
        previous.remoteVideoEnabled != next.remoteVideoEnabled ||
        previous.remoteVideoAvailable != next.remoteVideoAvailable ||
        previous.videoToggleInProgress != next.videoToggleInProgress ||
        previous.isFrontCamera != next.isFrontCamera ||
        previous.isMuted != next.isMuted ||
        previous.speakerOn != next.speakerOn ||
        previous.proximityNear != next.proximityNear ||
        previous.transportMode != next.transportMode ||
        previous.transportLabel != next.transportLabel ||
        previous.debugStatus != next.debugStatus ||
        previous.error != next.error ||
        previous.localStream?.id != next.localStream?.id ||
        previous.remoteStream?.id != next.remoteStream?.id;
  }

  String _resolveContactName(String? peerId) {
    return widget.appController.contactNameFor(peerId);
  }
}
