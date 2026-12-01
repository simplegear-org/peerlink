import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/profile/application/avatar_service.dart';
import 'package:peerlink/features/profile/application/peer_profile_read_model.dart';
import 'package:peerlink/ui/localization/app_language.dart';
import 'package:peerlink/ui/localization/app_strings.dart';
import 'package:peerlink/ui/screens/group_info_screen.dart';

class _Profiles extends Fake implements PeerProfileReadApi {
  @override
  Stream<String> get updatesStream => const Stream.empty();
  @override
  PeerProfileReadModel readForPeer(String peerId) => PeerProfileReadModel(
    peerId: peerId,
    displayName: 'Member',
    username: 'Member',
    contactDisplayName: null,
    about: '',
    isContact: false,
    isBlocked: false,
    isLocalPeer: false,
  );
}

class _Avatars extends Fake implements AvatarService {
  @override
  Stream<String> get updatesStream => const Stream.empty();
  @override
  String? avatarPathForPeer(String peerId) => null;
}

void main() {
  testWidgets('owner sees key delivery and confirms manual rotation', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    var rotations = 0;
    await tester.pumpWidget(
      MaterialApp(
        locale: AppLanguage.en.locale,
        localizationsDelegates: const [
          AppStrings.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppStrings.supportedLocales,
        home: GroupInfoScreen(
          chat: Chat(
            peerId: 'group:fixture',
            name: 'Group',
            isGroup: true,
            ownerPeerId: 'owner',
            memberPeerIds: ['owner', 'member'],
          ),
          peerProfile: _Profiles(),
          avatarService: _Avatars(),
          localPeerId: 'owner',
          readKeyDelivery: () async => (
            version: rotations + 1,
            members: 2,
            confirmed: rotations == 0 ? null : 1,
          ),
          onRotateKey: () async {
            rotations++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Key delivery'), 150);
    expect(find.text('v1 · ?/2'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.sync_lock));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Update group key').last);
    await tester.pumpAndSettle();
    expect(rotations, 1);
    expect(find.text('v2 · 1/2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('delivery reads follow lifecycle and discard stale completions', (
    tester,
  ) async {
    final updates = StreamController<String>.broadcast();
    addTearDown(updates.close);
    final pending = <Completer<({int version, int members, int? confirmed})>>[];
    final chat = Chat(
      peerId: 'group:fixture',
      name: 'Group',
      isGroup: true,
      ownerPeerId: 'owner',
      adminPeerIds: ['admin'],
      memberPeerIds: ['owner', 'admin'],
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpWidget(
      MaterialApp(
        home: GroupInfoScreen(
          chat: chat,
          peerProfile: _Profiles(),
          avatarService: _Avatars(),
          localPeerId: 'admin',
          groupUpdates: updates.stream,
          readKeyDelivery: () {
            final read =
                Completer<({int version, int members, int? confirmed})>();
            pending.add(read);
            return read.future;
          },
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 6));
    expect(pending, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.scrollUntilVisible(find.byIcon(Icons.sync_lock), 150);
    expect(pending, hasLength(1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    updates.add(chat.peerId);
    await tester.pump(const Duration(seconds: 6));
    expect(pending, hasLength(1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    pending[0].complete((version: 1, members: 2, confirmed: 2));
    await tester.pump();
    expect(pending, hasLength(2));
    expect(find.text('v1 · 2/2'), findsNothing);
    pending[1].complete((version: 2, members: 2, confirmed: 1));
    await tester.pump();
    expect(find.text('v2 · 1/2'), findsOneWidget);
    chat.adminPeerIds = [];
    updates.add(chat.peerId);
    await tester.pump();
    expect(find.byIcon(Icons.sync_lock), findsNothing);
    expect(pending, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('group owners see participants and no manual delivery action', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: AppLanguage.en.locale,
        localizationsDelegates: const [
          AppStrings.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppStrings.supportedLocales,
        home: GroupInfoScreen(
          chat: Chat(
            peerId: 'group:fixture',
            name: 'Group',
            isGroup: true,
            ownerPeerId: 'owner',
            memberPeerIds: ['owner', 'member'],
          ),
          peerProfile: _Profiles(),
          avatarService: _Avatars(),
          localPeerId: 'owner',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Member'), findsWidgets);
    expect(find.byIcon(Icons.sync_lock), findsNothing);
    expect(find.text('Repair delivery'), findsNothing);
  });
}
