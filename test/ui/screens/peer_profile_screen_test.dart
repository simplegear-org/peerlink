// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/profile/application/avatar_service.dart';
import 'package:peerlink/features/profile/application/peer_profile_read_model.dart';
import 'package:peerlink/ui/localization/app_language.dart';
import 'package:peerlink/ui/localization/app_strings.dart';
import 'package:peerlink/ui/screens/peer_profile_screen.dart';

class _ProfileReadApi implements PeerProfileReadApi {
  const _ProfileReadApi(this.value);

  final PeerProfileReadModel value;

  @override
  Stream<String> get updatesStream => const Stream<String>.empty();

  @override
  PeerProfileReadModel readForPeer(String peerId) => value;
}

class _AvatarService extends Fake implements AvatarService {
  @override
  Stream<String> get updatesStream => const Stream<String>.empty();

  @override
  String? avatarPathForPeer(String peerId) => null;
}

void main() {
  testWidgets('shows a contact alias separately from the PeerLink username', (
    tester,
  ) async {
    const peer = PeerProfileReadModel(
      peerId: 'peer-a',
      displayName: 'Remote Alice',
      username: 'Remote Alice',
      contactDisplayName: 'Alice from contacts',
      about: 'Remote about',
      isContact: true,
      isBlocked: false,
      isLocalPeer: false,
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: AppLanguage.en.locale,
        localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
          AppStrings.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppStrings.supportedLocales,
        home: PeerProfileScreen(
          peerId: peer.peerId,
          profile: const _ProfileReadApi(peer),
          avatarService: _AvatarService(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Alice from contacts'), findsOneWidget);
    expect(find.text('Username'), findsOneWidget);
    expect(find.text('Remote Alice'), findsOneWidget);
    expect(find.text('About'), findsOneWidget);
    expect(find.text('Remote about'), findsOneWidget);
  });
}
