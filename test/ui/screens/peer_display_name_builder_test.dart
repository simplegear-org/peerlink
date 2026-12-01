import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/profile/application/peer_display_name_service.dart';
import 'package:peerlink/features/profile/application/peer_profile_read_model.dart';
import 'package:peerlink/ui/widgets/peer_display_name_builder.dart';

class _Profiles extends Fake implements PeerProfileReadApi {
  _Profiles(this.names, this.events);
  final PeerDisplayNameApi names;
  final Stream<String> events;
  @override
  Stream<String> get updatesStream => events;
  @override
  PeerProfileReadModel readForPeer(String id) => PeerProfileReadModel(
    peerId: id,
    displayName: id,
    username: '',
    contactDisplayName: null,
    about: '',
    isContact: false,
    isBlocked: false,
    isLocalPeer: false,
    resolvedDisplayName: names.displayNameFor(id),
  );
}

void main() {
  testWidgets(
    'name updates repaint only the affected visible peer, including profile fallback',
    (tester) async {
      final events = StreamController<String>.broadcast();
      String? contact;
      var profileName = 'Profile';
      final names = PeerDisplayNameService(
        contactNameFor: (_) => contact,
        profileNameFor: (_) => profileName,
      );
      final profiles = _Profiles(names, events.stream);
      addTearDown(() async {
        await names.dispose();
        await events.close();
      });
      var builds = 0;
      Widget app({bool active = true}) => MaterialApp(
        home: PeerDisplayNameBuilder(
          peerId: 'peer',
          profile: profiles,
          isActive: active,
          builder: (_, name) {
            builds++;
            return Text(name);
          },
        ),
      );
      await tester.pumpWidget(app());
      expect(find.text('Profile'), findsOneWidget);
      events.add('other-peer');
      await tester.pump();
      await tester.pump();
      expect(builds, 1);
      contact = 'Contact';
      events.add('peer');
      await tester.pump();
      await tester.pump();
      expect(find.text('Contact'), findsOneWidget);
      await tester.pumpWidget(app(active: false));
      final beforeHidden = builds;
      contact = null;
      profileName = 'Updated profile';
      events.add('peer');
      await tester.pump();
      expect(builds, beforeHidden);
      await tester.pumpWidget(app());
      expect(find.text('Updated profile'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      expect(events.hasListener, isFalse);
    },
  );
}
