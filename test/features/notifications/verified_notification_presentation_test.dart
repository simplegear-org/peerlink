// SPDX-License-Identifier: MPL-2.0
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/notifications/domain/verified_notification_presentation.dart';

void main() {
  VerifiedNotificationPresentation? project({
    bool authenticated = true,
    bool durable = true,
    bool protected = true,
    bool complete = true,
    bool preview = false,
    bool denied = false,
    bool group = false,
    String? title,
    NotificationMessageKind kind = NotificationMessageKind.text,
  }) => VerifiedNotificationPresentation.afterDurableCommit(
    authenticated: authenticated,
    durable: durable,
    protectedStateAvailable: protected,
    migrationComplete: complete,
    previewEnabled: preview,
    blockedOrMuted: denied,
    messageId: 'm1',
    senderPeerId: 'peer-full-id',
    conversationId: 'conversation',
    contactName: 'Локальное имя',
    trustedProfileName: 'Профиль',
    trustedGroupTitle: title,
    group: group,
    kind: kind,
    verifiedText: 'Привет',
    verifiedCaption: 'Подпись',
  );
  test('local alias then trusted profile then full PeerID', () {
    expect(
      VerifiedNotificationPresentation.resolveSender(
        'full-peer',
        'Alias',
        'Profile',
      ),
      'Alias',
    );
    expect(
      VerifiedNotificationPresentation.resolveSender(
        'full-peer',
        'full-peer',
        'Profile',
      ),
      'Profile',
    );
    expect(
      VerifiedNotificationPresentation.resolveSender(
        'full-peer',
        '',
        'Profile',
      ),
      'Profile',
    );
    expect(
      VerifiedNotificationPresentation.resolveSender('full-peer', null, null),
      'full-peer',
    );
    final longId = 'p' * 128;
    expect(
      VerifiedNotificationPresentation.resolveSender(longId, longId, null),
      longId,
    );
    expect(
      VerifiedNotificationPresentation.resolveSender('', null, null),
      'PeerLink',
    );
  });
  test(
    'bidi, controls, invalid surrogates and oversized names are bounded',
    () {
      final raw = 'A\u202e\u2066\u200b\n\r\u0000B';
      expect(VerifiedNotificationPresentation.sanitize(raw, 80), 'AB');
      expect(
        VerifiedNotificationPresentation.sanitize('🙂' * 1000, 80).runes.length,
        80,
      );
      expect(
        VerifiedNotificationPresentation.sanitize(
          String.fromCharCode(0xd800),
          80,
        ),
        '',
      );
    },
  );
  test('preview is opt-in and identity is local', () {
    expect(project()!.title, 'Локальное имя');
    expect(project()!.body, 'Сообщение');
    expect(project(preview: true)!.body, 'Привет');
  });
  test('known group title and participant; unknown group falls back', () {
    expect(
      project(group: true, title: 'Команда', preview: true)!.body,
      'Локальное имя: Привет',
    );
    expect(project(group: true, title: 'Команда')!.title, 'Команда');
    expect(project(group: true), isNull);
    expect(project(group: true, title: 'conversation'), isNull);
  });
  for (final kind in NotificationMessageKind.values.skip(1)) {
    test(
      '${kind.name} type independent of download, caption only if opted in',
      () {
        expect(project(kind: kind)!.body, isNot(contains('Подпись')));
        expect(project(kind: kind, preview: true)!.body, contains('Подпись'));
      },
    );
  }
  test(
    'no preview without authentication, commit, protected state or admission',
    () {
      expect(project(authenticated: false), isNull);
      expect(project(durable: false), isNull);
      expect(
        project(protected: false, preview: true),
        isNull,
      ); // BFU/denied AFU
      expect(project(complete: false, preview: true), isNull);
      expect(project(denied: true, preview: true), isNull);
    },
  );
  test('notification IDs are stable and length framed', () {
    expect(
      project()!.stableNotificationId,
      project(preview: true)!.stableNotificationId,
    );
    expect(project()!.toString(), isNot(contains('Привет')));
    expect(project()!.toString(), isNot(contains('Локальное имя')));
  });
}
