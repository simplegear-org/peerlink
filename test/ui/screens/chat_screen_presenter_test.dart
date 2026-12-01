import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/profile/application/peer_profile_read_model.dart';
import 'package:peerlink/ui/screens/chat_screen_presenter.dart';
import 'package:peerlink/ui/state/chat_controller.dart';
import 'package:peerlink/ui/state/presence_service.dart';
import 'package:peerlink/ui/localization/app_strings.dart';
import 'package:peerlink/features/chat/application/chat_controller_models.dart';

class _Profiles extends Fake implements PeerProfileReadApi {
  String? contactName;
  String username = '';

  @override
  PeerProfileReadModel readForPeer(String peerId) => PeerProfileReadModel(
    peerId: peerId,
    displayName: username.isEmpty ? '1234...7890' : username,
    username: username,
    contactDisplayName: contactName,
    about: '',
    isContact: contactName != null,
    isBlocked: false,
    isLocalPeer: false,
  );
}

class _Controller extends Fake implements ChatController {
  @override
  String get localPeerId => 'self';
  @override
  String? contactNameForPeer(String peerId) => null;
}

class _Presence extends Fake implements PresenceService {}

class _Strings extends Fake implements AppStrings {}

void main() {
  test('group sender and reply prefer contact, then profile, then peer ID', () {
    final profiles = _Profiles();
    final presenter = ChatScreenPresenter(
      peerProfile: profiles,
      chat: () => Chat(peerId: 'group:test', name: 'Group', isGroup: true),
      controller: () => _Controller(),
      presenceService: () => _Presence(),
      strings: () => _Strings(),
      connectionStatus: () => ChatConnectionStatus.disconnected,
      connectionError: () => null,
      isGroupChat: () => true,
    );
    final message = Message(
      id: 'm',
      peerId: 'group:test',
      text: 'test',
      incoming: true,
      timestamp: DateTime(2026),
      senderPeerId: '1234567890',
      replyToSenderPeerId: '1234567890',
    );
    for (final expected in ['1234...7890', 'PeerLink name', 'Contact name']) {
      if (expected == 'PeerLink name') profiles.username = expected;
      if (expected == 'Contact name') profiles.contactName = expected;
      expect(presenter.senderLabelFor(message), expected);
      expect(presenter.replySenderLabelForPreview(message), expected);
      expect(presenter.replySenderLabelFor(message), expected);
    }
  });
}
