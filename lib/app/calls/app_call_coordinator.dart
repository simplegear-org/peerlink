// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/features/calls/platform/ios_callkit_service.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';

typedef AppCallRouteSync = Future<void> Function(CallState state);
typedef AppCallErrorPresenter = void Function(String error);
typedef AppCallHistoryChanged = void Function();
typedef AppCallMissedBadgeRefresh =
    Future<void> Function({required bool markSeen});
typedef AppCallRecorder = Future<void> Function(CallState state);

class AppCallCoordinator {
  AppCallCoordinator({
    required CallsApi calls,
    required bool Function() canHandleExternalInteraction,
    required AppCallRecorder recordCall,
    required AppCallRouteSync syncCallRoute,
    required AppCallMissedBadgeRefresh refreshMissedCallsBadge,
    required void Function() showCallsTab,
    void Function(CallState state)? onCallStateChanged,
    Future<void> Function({required String peerId, required String callId})?
    onIncomingCallHandled,
    Future<bool> Function({required String peerId, required String callId})?
    isIncomingCallEnded,
    Future<bool> Function({required String peerId, required String callId})?
    isIncomingCallDeclined,
    Stream<(String, String)> androidNotificationDeclines = const Stream.empty(),
    Future<bool> Function({required String peerId, required String callId})?
    declineStoredIncomingCall,
    required AppCallHistoryChanged onHistoryChanged,
    required AppCallErrorPresenter showError,
    IosCallkitService? iosCallkitService,
    AndroidCallNotificationService androidCallNotifications =
        const AndroidCallNotificationService(),
    String Function(String peerId)? incomingCallerName,
  }) : _calls = calls,
       _canHandleExternalInteraction = canHandleExternalInteraction,
       _recordCall = recordCall,
       _syncCallRoute = syncCallRoute,
       _refreshMissedCallsBadge = refreshMissedCallsBadge,
       _showCallsTab = showCallsTab,
       _onCallStateChanged = onCallStateChanged,
       _onIncomingCallHandled = onIncomingCallHandled,
       _isIncomingCallEnded = isIncomingCallEnded,
       _isIncomingCallDeclined = isIncomingCallDeclined,
       _androidNotificationDeclines = androidNotificationDeclines,
       _declineStoredIncomingCall = declineStoredIncomingCall,
       _onHistoryChanged = onHistoryChanged,
       _showError = showError,
       _iosCallkitService = iosCallkitService ?? IosCallkitService.instance,
       _androidCallNotifications = androidCallNotifications,
       _incomingCallerName = incomingCallerName,
       currentState = calls.callState;

  final CallsApi _calls;
  final bool Function() _canHandleExternalInteraction;
  final AppCallRecorder _recordCall;
  final AppCallRouteSync _syncCallRoute;
  final AppCallMissedBadgeRefresh _refreshMissedCallsBadge;
  final void Function() _showCallsTab;
  final void Function(CallState state)? _onCallStateChanged;
  final Future<void> Function({required String peerId, required String callId})?
  _onIncomingCallHandled;
  final Future<bool> Function({required String peerId, required String callId})?
  _isIncomingCallEnded;
  final Future<bool> Function({required String peerId, required String callId})?
  _isIncomingCallDeclined;
  final Stream<(String, String)> _androidNotificationDeclines;
  final Future<bool> Function({required String peerId, required String callId})?
  _declineStoredIncomingCall;
  final _notificationDeclinesInFlight = <(String, String)>{};
  StreamSubscription<(String, String)>? _declineSubscription;
  final AppCallHistoryChanged _onHistoryChanged;
  final AppCallErrorPresenter _showError;
  final IosCallkitService _iosCallkitService;
  final AndroidCallNotificationService _androidCallNotifications;
  final String Function(String peerId)? _incomingCallerName;
  StreamSubscription<CallState>? _callStateSubscription;
  StreamSubscription<void>? _openCallScreenSubscription;
  StreamSubscription<void>? _incomingPresentationSubscription;
  String? _lastRecordedCallId;
  (String, bool)? _dismissedAndroidCall;
  (String, String)? _handledIncomingPush;
  (String?, String?, CallPhase)? _lastPlatformTransition;

  CallState currentState;

  void start() {
    _declineSubscription = _androidNotificationDeclines.listen(
      (action) => _observe(_handleNotificationDecline(action)),
      onError: (Object error) => AppFileLogger.log(
        '[call_notification] action stream failed (${error.runtimeType})',
      ),
    );
    _openCallScreenSubscription = _iosCallkitService.onOpenCallScreen.listen((
      _,
    ) {
      if (!_canHandleExternalInteraction()) {
        return;
      }
      _showCallsTab();
      _observe(_refreshMissedCallsBadge(markSeen: false));
      _observe(_syncCallRoute(currentState));
    });
    _incomingPresentationSubscription =
        _iosCallkitService.onIncomingPresentationChanged.listen((_) {
          final state = _calls.callState;
          if (state.isIncoming) _observe(_syncCallRoute(state));
        });
    _callStateSubscription = _calls.callStateStream.listen(_handleCallState);
    // A broadcast stream does not replay a terminal state reached before the
    // local UI attached to the runtime. Handle the current snapshot as well.
    _handleCallState(_calls.callState);
    reconcileIncomingCall();
  }

  /// A headless end may have committed while the foreground engine was paused.
  void reconcileIncomingCall() {
    _observe(_reconcileIncomingCall());
  }

  Future<void> _reconcileIncomingCall() async {
    final state = _calls.callState;
    final peerId = state.peerId;
    final callId = state.callId;
    final ended = _isIncomingCallEnded;
    if (!state.isIncoming ||
        peerId == null ||
        callId == null ||
        ended == null) {
      return;
    }
    final isEnded = await ended(peerId: peerId, callId: callId);
    final isDeclined =
        isEnded &&
        await (_isIncomingCallDeclined?.call(peerId: peerId, callId: callId) ??
            Future.value(false));
    if (isEnded &&
        _calls.callState.isIncoming &&
        _calls.callState.callId == callId &&
        _calls.callState.peerId == peerId) {
      if (isDeclined) {
        await _declineMatchingIncomingCall(peerId, callId);
      } else {
        await _calls.endCallFromRemotePush(peerId: peerId, callId: callId);
      }
    }
  }

  Future<void> _declineMatchingIncomingCall(
    String peerId,
    String callId, {
    bool fromNotification = false,
  }) async {
    final state = _calls.callState;
    final sameCall = state.peerId == peerId && state.callId == callId;
    final matches = state.isIncoming && sameCall;
    final declineStored = fromNotification ? _declineStoredIncomingCall : null;
    if (!matches && declineStored == null) {
      return;
    }
    var historyChanged = false;
    try {
      if (matches) {
        await _calls.rejectIncomingCall();
      } else if (!sameCall) {
        historyChanged = await declineStored!(peerId: peerId, callId: callId);
      }
      await AppFileLogger.context.trace(
        DiagnosticEventCode.callNotificationDecline,
        DiagnosticComponent.calls,
        DiagnosticStage.ack,
        () => _androidCallNotifications.acknowledgeDecline(callId),
      );
    } catch (error, stackTrace) {
      try {
        await AppFileLogger.context.trace(
          DiagnosticEventCode.callNotificationDecline,
          DiagnosticComponent.calls,
          DiagnosticStage.recovery,
          () => _androidCallNotifications.releaseDecline(callId),
        );
      } catch (_) {
        // The failed release is traced; the native lease can still expire.
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
    if (historyChanged) _onHistoryChanged();
    if (matches) await _syncCallRoute(_calls.callState);
  }

  Future<void> _handleNotificationDecline((String, String) action) async {
    if (!_notificationDeclinesInFlight.add(action)) return;
    try {
      await AppFileLogger.newContext.trace(
        DiagnosticEventCode.callNotificationDecline,
        DiagnosticComponent.calls,
        DiagnosticStage.operation,
        () => _declineMatchingIncomingCall(
          action.$1,
          action.$2,
          fromNotification: true,
        ),
      );
    } finally {
      _notificationDeclinesInFlight.remove(action);
    }
  }

  void _observe(Future<void> operation) {
    unawaited(
      operation.catchError((Object error) {
        AppFileLogger.log(
          'Call UI/history operation failed (${error.runtimeType})',
        );
      }),
    );
  }

  void _handleCallState(CallState state) {
    currentState = state;
    _onCallStateChanged?.call(state);
    _observe(_syncCallRoute(state));
    final callId = state.callId;
    final transition = (state.peerId, callId, state.phase);
    final platformTransitionChanged = _lastPlatformTransition != transition;
    _lastPlatformTransition = transition;
    if (platformTransitionChanged &&
        state.isIncoming &&
        callId != null &&
        state.peerId != null) {
      final peerId = state.peerId!;
      _observe(
        _androidCallNotifications.showIncomingCall(
          peerId: peerId,
          callId: callId,
          isVideo: state.mediaType == CallMediaType.video,
          callerName: _incomingCallerName?.call(peerId) ?? peerId,
        ),
      );
    }
    if (platformTransitionChanged &&
        callId != null &&
        callId.isNotEmpty &&
        (state.phase == CallPhase.connecting ||
            state.phase == CallPhase.active ||
            state.phase == CallPhase.ended ||
            state.phase == CallPhase.failed)) {
      final terminal =
          state.phase == CallPhase.ended || state.phase == CallPhase.failed;
      final dismissal = (callId, terminal);
      if (_dismissedAndroidCall != dismissal) {
        _dismissedAndroidCall = dismissal;
        _observe(_dismissAndroidCall(dismissal));
      }
      final peerId = state.peerId;
      final handled = _onIncomingCallHandled;
      if (state.direction == CallDirection.incoming &&
          peerId != null &&
          peerId.isNotEmpty &&
          handled != null &&
          _handledIncomingPush != (peerId, callId) &&
          (state.phase == CallPhase.connecting ||
              state.phase == CallPhase.active)) {
        _handledIncomingPush = (peerId, callId);
        _observe(_markIncomingPushHandled(peerId, callId));
      }
    }

    _observe(_maybeRecordCall(state));
    if (state.phase == CallPhase.failed && state.error != null) {
      _showError(state.error!);
    }
  }

  Future<void> _dismissAndroidCall((String, bool) dismissal) async {
    try {
      final (callId, terminal) = dismissal;
      if (terminal) {
        await _androidCallNotifications.cancelIncomingCall(callId);
      } else {
        await _androidCallNotifications.connectIncomingCall(callId);
      }
    } catch (_) {
      if (_dismissedAndroidCall == dismissal) _dismissedAndroidCall = null;
      rethrow;
    }
  }

  Future<void> _markIncomingPushHandled(String peerId, String callId) async {
    try {
      await _onIncomingCallHandled!(peerId: peerId, callId: callId);
    } catch (_) {
      if (_handledIncomingPush == (peerId, callId)) _handledIncomingPush = null;
      rethrow;
    }
  }

  Future<void> dispose() async {
    await _declineSubscription?.cancel();
    await _callStateSubscription?.cancel();
    await _openCallScreenSubscription?.cancel();
    await _incomingPresentationSubscription?.cancel();
  }

  Future<void> _maybeRecordCall(CallState next) async {
    final callId = next.callId;
    final isTerminal =
        next.phase == CallPhase.ended || next.phase == CallPhase.failed;
    if (!isTerminal || callId == null || callId.isEmpty) {
      return;
    }
    if (_lastRecordedCallId == callId) {
      return;
    }

    final peerId = next.peerId;
    final direction = next.direction;
    if (peerId == null || peerId.isEmpty || direction == null) {
      return;
    }

    _lastRecordedCallId = callId;
    try {
      await _recordCall(next);
    } catch (_) {
      // A persistence failure must not make a later terminal replay disappear.
      if (_lastRecordedCallId == callId) _lastRecordedCallId = null;
      rethrow;
    }
    _onHistoryChanged();
    await _refreshMissedCallsBadge(markSeen: false);
  }
}
