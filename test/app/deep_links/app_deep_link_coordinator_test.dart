import 'package:peerlink/app/deep_links/app_deep_link_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/ui/state/app_restriction_controller.dart';
import 'package:peerlink/ui/state/contacts_controller.dart';
import 'package:peerlink/ui/state/settings_controller.dart';

class _Calls extends Fake implements CallsApi {
  CallState state = CallState.idle;
  bool allowInvite = true;
  int answers = 0;
  int declines = 0;
  @override
  CallState get callState => state;
  @override
  Future<void> presentIncomingCallFromPush({
    required String peerId,
    required String callId,
    CallMediaType mediaType = CallMediaType.audio,
  }) async {
    if (allowInvite && state.phase == CallPhase.idle) {
      state = CallState(
        phase: CallPhase.incomingRinging,
        peerId: peerId,
        callId: callId,
        direction: CallDirection.incoming,
        mediaType: mediaType,
      );
    }
  }

  @override
  Future<void> acceptIncomingCall() async {
    answers++;
    state = state.copyWith(phase: CallPhase.connecting);
  }

  @override
  Future<void> rejectIncomingCall() async {
    declines++;
    state = state.copyWith(phase: CallPhase.ended);
  }
}

class _Identity extends Fake implements IdentityApi {}

class _Settings extends Fake implements SettingsController {}

class _Contacts extends Fake implements ContactsController {}

class _Restrictions extends Fake implements AppRestrictionController {
  bool blocked = false;
  @override
  bool shouldDropExternalInteraction(String label) => blocked;
}

AppDeepLinkCoordinator _coordinator(
  _Calls calls,
  _Restrictions restrictions,
  List<CallState> routes,
  List<String> errors,
) => AppDeepLinkCoordinator(
  calls: calls,
  identity: _Identity(),
  settingsController: _Settings(),
  contactsController: _Contacts(),
  restrictionController: restrictions,
  syncCallRoute: (state) async {
    routes.add(state);
  },
  refreshMissedCallsBadge: ({required markSeen}) async {
    throw StateError('Notification action must not mark missed calls seen');
  },
  showContactsTab: () {},
  showCallsTab: () {},
  showSettingsTab: () {},
  openPersistedChat: (_) async {},
  onServerSettingsMerged: () {},
  onAccountPairingRequestSent: () {},
  onContactAdded: (_) {},
  onError: errors.add,
);
String callLink(String action) =>
    'peerlink://call?type=call_invite&'
    'callerUserId=peer&callId=call&mediaType=audio&callAction=$action';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final action in ['answer', 'decline']) {
    test('$action restores the incoming call and executes once', () async {
      final calls = _Calls();
      final routes = <CallState>[];
      final errors = <String>[];
      final handler = _coordinator(calls, _Restrictions(), routes, errors);
      await handler.handle(callLink(action));
      await handler.handle(callLink(action));
      expect(calls.answers, action == 'answer' ? 1 : 0);
      expect(calls.declines, action == 'decline' ? 1 : 0);
      expect(
        routes.single.phase,
        action == 'answer' ? CallPhase.connecting : CallPhase.ended,
      );
      expect(errors, isEmpty);
    });
    test(
      '$action ignores ended, blocked and unrelated notifications',
      () async {
        for (final state in [
          CallState.idle,
          const CallState(
            phase: CallPhase.incomingRinging,
            peerId: 'other',
            callId: 'call',
          ),
          const CallState(
            phase: CallPhase.incomingRinging,
            peerId: 'peer',
            callId: 'other',
          ),
          const CallState(
            phase: CallPhase.active,
            peerId: 'peer',
            callId: 'call',
          ),
          const CallState(
            phase: CallPhase.ended,
            peerId: 'peer',
            callId: 'call',
          ),
        ]) {
          final calls = _Calls()
            ..allowInvite = false
            ..state = state;
          final routes = <CallState>[];
          final errors = <String>[];
          await _coordinator(
            calls,
            _Restrictions(),
            routes,
            errors,
          ).handle(callLink(action));
          expect(calls.answers + calls.declines, 0);
          expect(routes, isEmpty);
          expect(errors, isEmpty);
        }
        final calls = _Calls();
        final restrictions = _Restrictions()..blocked = true;
        await _coordinator(
          calls,
          restrictions,
          [],
          [],
        ).handle(callLink(action));
        expect(calls.state, CallState.idle);
        expect(calls.answers + calls.declines, 0);
      },
    );
  }

  test('extractDeepLinkCandidate keeps direct uri', () {
    expect(
      AppDeepLinkCoordinator.extractDeepLinkCandidate(
        'peerlink://invite?payload=abc',
      ),
      'peerlink://invite?payload=abc',
    );
  });

  test('extractDeepLinkCandidate extracts uri from shared text', () {
    expect(
      AppDeepLinkCoordinator.extractDeepLinkCandidate(
        'Open this: https://simplegear.org/invite?payload=abc.',
      ),
      'https://simplegear.org/invite?payload=abc',
    );
  });

  test('resolves website short-invite fallback scheme', () {
    expect(
      AppDeepLinkCoordinator.resolveShortInviteUri(
        Uri.parse(
          'peerlink://invite?url=https%3A%2F%2Fsimplegear.org%2Fi%2Fabcdefghijklmnopqrstuv',
        ),
      ),
      Uri.parse('https://simplegear.org/i/abcdefghijklmnopqrstuv'),
    );
  });
}
