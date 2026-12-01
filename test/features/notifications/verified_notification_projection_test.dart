// SPDX-License-Identifier: MPL-2.0
import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/notifications/application/verified_notification_projection.dart';
import 'package:peerlink/features/notifications/domain/notification_mute_state.dart';
import 'package:peerlink/features/notifications/application/notification_message_hint.dart';

void main() {
  Message message({bool media = false, String? mime, String? name}) => Message(
    id: 'm',
    peerId: 'peer',
    senderPeerId: 'peer',
    text: media ? name ?? 'file' : 'Verified text',
    incoming: true,
    timestamp: DateTime.utc(2026),
    kind: media ? MessageKind.file : MessageKind.text,
    fileName: name,
    mimeType: mime,
  );
  VerifiedNotificationProjection projector(
    Message? value, {
    bool blocked = false,
    bool muted = false,
    bool preview = false,
    Chat? chat,
    String? alias = 'Alias',
    String? profile = 'Profile',
    NotificationMessageHint? target,
    String? localPeerId = 'local',
    DiagnosticContext? diagnostic,
  }) => VerifiedNotificationProjection(
    target: target,
    localPeerId: localPeerId,
    diagnostic: diagnostic,
    check: () {},
    readMessage: () async =>
        value == null ? null : (message: value, chat: chat),
    contactName: (_) async => alias,
    profileName: (_) async => profile,
    isBlocked: (_) async => blocked,
    readPreview: () async => preview,
    readMute: () async => NotificationMuteState.empty().withMuted(
      channel: NotificationMuteChannel.directMessage,
      id: 'peer',
      muted: muted,
    ),
  );
  test(
    'committed direct message uses alias/profile/full ID and opt-in content',
    () async {
      expect(
        (await projector(message()).project())!.presentation!.body,
        'Сообщение',
      );
      expect(
        (await projector(
          message(),
          preview: true,
        ).project())!.presentation!.body,
        'Verified text',
      );
      expect(
        (await projector(message()).project())!.presentation!.title,
        'Alias',
      );
      expect(
        (await projector(
          message(),
          alias: null,
        ).project())!.presentation!.title,
        'Profile',
      );
      expect(
        (await projector(
          message(),
          alias: null,
          profile: null,
        ).project())!.presentation!.title,
        'peer',
      );
    },
  );
  for (final change in [
    'valid',
    'wrong_message',
    'wrong_sender',
    'wrong_recipient',
    'read',
    'outgoing',
    'blocked',
    'preview_off',
  ]) {
    test('target lookup validates persisted unread message: $change', () async {
      final stored = message();
      if (change == 'read') stored.isRead = true;
      final target = NotificationMessageHint.fromWire({
        'type': 'direct_update',
        'purpose': 'message_wakeup',
        'lastSeq': change == 'wrong_message' ? 'other' : 'm',
        'senderUserId': change == 'wrong_sender' ? 'other' : 'peer',
        'directPeerId': change == 'wrong_recipient' ? 'other' : 'local',
      });
      final projected = await projector(
        change == 'outgoing'
            ? Message(
                id: 'm',
                peerId: 'peer',
                senderPeerId: 'peer',
                text: 'private',
                incoming: false,
                timestamp: DateTime.utc(2026),
                kind: MessageKind.text,
              )
            : stored,
        target: target,
        blocked: change == 'blocked',
        preview: change != 'preview_off',
      ).project();
      if (change == 'valid' || change == 'preview_off') {
        expect(
          projected!.presentation!.body,
          change == 'valid' ? 'Verified text' : 'Сообщение',
        );
      } else {
        expect(projected, isNull);
      }
    });
  }
  test('message hint parser rejects malformed/control/oversized input', () {
    final valid = {
      'type': 'direct_update',
      'purpose': 'message_wakeup',
      'lastSeq': 'm',
      'senderUserId': 'peer',
      'directPeerId': 'local',
    };
    for (final value in [
      null,
      {},
      {...valid, 'lastSeq': ''},
      {...valid, 'lastSeq': 'a' * 513},
      {...valid, 'type': 'group_key'},
      {...valid, 'purpose': 'control_wakeup'},
      {...valid, 'lastSeq': 'bad\nvalue'},
      {...valid, 'root': '/private'},
    ]) {
      expect(NotificationMessageHint.fromWire(value), isNull);
    }
  });

  for (final checkpoint in [
    DiagnosticCheckpoint.notificationTargetIdentity,
    DiagnosticCheckpoint.notificationTargetRecipient,
    DiagnosticCheckpoint.notificationTargetScope,
    DiagnosticCheckpoint.notificationTargetSender,
    DiagnosticCheckpoint.notificationTargetDirection,
    DiagnosticCheckpoint.notificationTargetUnread,
    DiagnosticCheckpoint.notificationTargetMembership,
    DiagnosticCheckpoint.notificationTargetAccess,
    DiagnosticCheckpoint.notificationTargetMute,
    DiagnosticCheckpoint.notificationTargetPresentation,
    DiagnosticCheckpoint.notificationTargetTitle,
  ]) {
    test(
      'target rejection exports exact safe guard: ${checkpoint.name}',
      () async {
        final records = <String>[];
        final logger = DiagnosticLogger(
          console: records.add,
          file: records.add,
          enabled: (_) => true,
        );
        final context = logger.context().forProcess(DiagnosticProcessRole.nse);
        var local = 'local';
        var stored = message();
        Chat? chat;
        var group = false;
        if (checkpoint == DiagnosticCheckpoint.notificationTargetIdentity) {
          local = 'peer';
        }
        if (checkpoint == DiagnosticCheckpoint.notificationTargetDirection) {
          stored = Message(
            id: 'm',
            peerId: 'peer',
            senderPeerId: 'peer',
            text: 'PRIVATE_CANARY',
            incoming: false,
            timestamp: DateTime.utc(2026),
          );
        }
        if (checkpoint == DiagnosticCheckpoint.notificationTargetUnread) {
          stored.isRead = true;
        }
        if (checkpoint == DiagnosticCheckpoint.notificationTargetSender) {
          stored = Message(
            id: 'm',
            peerId: 'peer',
            senderPeerId: 'other',
            text: 'PRIVATE_CANARY',
            incoming: true,
            timestamp: DateTime.utc(2026),
          );
        }
        if (checkpoint == DiagnosticCheckpoint.notificationTargetMembership ||
            checkpoint == DiagnosticCheckpoint.notificationTargetTitle) {
          group = true;
          stored = Message(
            id: 'm',
            peerId: 'group:g',
            senderPeerId: 'peer',
            text: 'PRIVATE_CANARY',
            incoming: true,
            timestamp: DateTime.utc(2026),
          );
          chat = Chat(
            peerId: 'group:g',
            name: checkpoint == DiagnosticCheckpoint.notificationTargetTitle
                ? 'group:g'
                : 'PRIVATE_GROUP',
            isGroup: true,
            memberPeerIds:
                checkpoint == DiagnosticCheckpoint.notificationTargetMembership
                ? ['peer']
                : ['peer', local],
          );
        }
        if (checkpoint == DiagnosticCheckpoint.notificationTargetPresentation) {
          // A target-free projection still validates canonical metadata bounds.
          stored = Message(
            id: 'x' * 513,
            peerId: 'peer',
            senderPeerId: 'peer',
            text: 'PRIVATE_CANARY',
            incoming: true,
            timestamp: DateTime.utc(2026),
          );
        }
        final target = NotificationMessageHint.fromWire({
          'type': group ? 'group_update' : 'direct_update',
          'purpose': 'message_wakeup',
          'lastSeq': checkpoint == DiagnosticCheckpoint.notificationTargetScope
              ? 'other'
              : 'm',
          'senderUserId': 'peer',
          if (group)
            'groupId': 'group:g'
          else
            'directPeerId':
                checkpoint == DiagnosticCheckpoint.notificationTargetRecipient
                ? 'other'
                : local,
        });
        expect(
          await projector(
            stored,
            target:
                checkpoint ==
                    DiagnosticCheckpoint.notificationTargetPresentation
                ? null
                : target,
            localPeerId: local,
            chat: chat,
            diagnostic: context,
            blocked:
                checkpoint == DiagnosticCheckpoint.notificationTargetAccess,
            muted: checkpoint == DiagnosticCheckpoint.notificationTargetMute,
          ).project(),
          isNull,
        );
        final expected = checkpoint.name.replaceAllMapped(
          RegExp('[A-Z]'),
          (m) => '_${m[0]!.toLowerCase()}',
        );
        final events = records.map(jsonDecode).whereType<Map>().toList();
        expect(events, isNotEmpty);
        expect(
          events.every(
            (r) =>
                r['checkpoint'] == expected &&
                r['event_code'] == 'NOTIFICATION_PRESENTATION' &&
                r['result'] == 'deferred' &&
                r['reason_code'] != 'none' &&
                r['operation_id'] == context.operationId &&
                r['run_id'] == context.runId &&
                r['process_role'] == 'nse',
          ),
          true,
        );
        for (final secret in [
          'PRIVATE_CANARY',
          'PRIVATE_GROUP',
          'Verified text',
          '"peer"',
          'group:g',
        ]) {
          expect(records.join(), isNot(contains(secret)));
        }
      },
    );
  }

  test('diagnostic write failure preserves target rejection', () async {
    final logger = DiagnosticLogger(
      console: (_) {},
      file: (_) {
        throw StateError('PRIVATE_RAW');
      },
      enabled: (_) => true,
    );
    expect(
      await projector(
        message(),
        blocked: true,
        diagnostic: logger.context(),
      ).project(),
      isNull,
    );
  });
  test(
    'blocked, muted and absent committed message produce no replacement',
    () async {
      expect(await projector(message(), blocked: true).project(), isNull);
      expect(await projector(message(), muted: true).project(), isNull);
      expect(await projector(null).project(), isNull);
    },
  );
  test('group sender must be a known member; title is local', () async {
    final chat = Chat(
      peerId: 'group:g',
      name: 'Local group',
      isGroup: true,
      memberPeerIds: ['peer'],
    );
    final projected = await projector(
      message(),
      chat: chat,
      preview: true,
    ).project();
    expect(projected!.presentation!.title, 'Local group');
    expect(projected.presentation!.body, 'Alias: Verified text');
    chat.memberPeerIds = [];
    expect(await projector(message(), chat: chat).project(), isNull);
  });
  for (final fixture in [
    ('image/png', 'photo.png', 'Фото'),
    ('video/mp4', 'video.mp4', 'Видео'),
    ('audio/mp4', 'voice_1.m4a', 'Голосовое сообщение'),
    ('audio/wav', 'audio.wav', 'Аудио'),
    ('application/pdf', 'document.pdf', 'Файл'),
  ]) {
    test(
      '${fixture.$3} uses authenticated metadata; filename is not a caption',
      () async {
        final result = await projector(
          message(media: true, mime: fixture.$1, name: fixture.$2),
          preview: true,
        ).project();
        expect(result!.presentation!.body, fixture.$3);
      },
    );
  }
}
