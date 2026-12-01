// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Source-derived fixture, never calls today's Drift schema/writers.
/// Payload keys/layout are pinned to ac44c31 (3.14.3+2026092202).
class Legacy3143Fixture {
  Legacy3143Fixture(this.root);
  final Directory root;
  final mediaBytes = <String, List<int>>{};

  File file(String relative) => File('${root.path}/$relative');

  Future<void> create({int textMessages = 12, int mediaCopies = 1}) async {
    final source = file('sqlite/peerlink_chat.sqlite');
    await source.parent.create(recursive: true);
    final db = sqlite3.open(source.path);
    try {
      db.execute(
        await File('test/fixtures/storage_3143/schema.sql').readAsString(),
      );
      db.execute('BEGIN');
      for (final peer in ['peer', 'group:fixture']) {
        Map<String, Object?>? last;
        for (var i = 0; i < textMessages; i++) {
          last = {
            ...message(peer, 'text-$i', i),
            'isRead': i < textMessages - 3,
          };
          insert(db, last);
        }
        for (var copy = 0; copy < mediaCopies; copy++) {
          for (final type in ['jpg', 'mp4', 'mp3', 'm4a']) {
            final name = 'sample-$copy.$type';
            final relative = 'media/$peer/$name';
            // Deterministic bytes include shared content, not codec fixtures.
            final bytes = List<int>.generate(
              4096,
              (i) => (i + type.codeUnitAt(0) + copy) % 256,
            );
            mediaBytes[relative] = bytes;
            await file(relative).parent.create(recursive: true);
            await file(relative).writeAsBytes(bytes);
            last = {
              ...message(peer, name, textMessages + copy),
              'kind': 'file',
              'fileName': name,
              'mimeType': type == 'mp4'
                  ? 'video/mp4'
                  : type == 'jpg'
                  ? 'image/jpeg'
                  : 'audio/mp4',
              'fileSizeBytes': bytes.length,
              'localFilePath': file(relative).path,
              'thumbnailPath': type == 'mp4'
                  ? file('media/$peer/sample-$copy.jpg').path
                  : null,
              'incoming': false,
              'status': 'failed',
              'receiptStatus': 'pending',
              'transferId': 'pending-$copy-$type',
            };
            insert(db, last);
          }
        }
        db.execute('INSERT INTO chat_summaries VALUES (?, ?, ?, 1, 0, ?, ?)', [
          peer,
          'Fixture',
          3,
          jsonEncode(last),
          1,
        ]);
      }
      db.execute('COMMIT');
    } finally {
      db.close();
    }
    const groupAvatar = 'media/_group_avatars/group.jpg';
    mediaBytes[groupAvatar] = [5, 6, 7];
    await file(groupAvatar).parent.create(recursive: true);
    await file(groupAvatar).writeAsBytes(mediaBytes[groupAvatar]!);
    for (final entry in {
      'settings': {
        'theme': 'dark',
        'local_avatar_bytes_b64_v1': base64Encode([7, 8, 9]),
        'reliable.delivered_envelopes.v1': ['delivered-fixture'],
        'reliable.pending_operations.v1': [
          for (final kind in ['directPayload', 'groupPayload'])
            {
              'operationId': 'operation-$kind',
              'kind': kind,
              'targetId': kind == 'directPayload' ? 'peer' : 'group:fixture',
              'payload': {'type': 'text', 'text': 'Queued fixture'},
              'recipients': ['peer'],
              'messageId': 'pending-message-$kind',
              'forcePlain': false,
              'attempts': 3,
              'nextAttemptMs': 0,
            },
          {
            'operationId': 'operation-members',
            'kind': 'groupMembers',
            'groupId': 'group:fixture',
            'ownerPeerId': 'self',
            'memberPeerIds': ['peer', 'self'],
            'ttlSeconds': 900,
            'attempts': 2,
            'nextAttemptMs': 0,
          },
        ],
        'peer_avatars_v1': {
          'peer': {
            'path': '',
            'updatedAtMs': 1,
            'mimeType': 'image/jpeg',
            'embeddedBytesBase64': base64Encode([4, 5, 6]),
          },
        },
      },
      'contacts': {
        'peer': {'name': 'Manual name'},
      },
      'group_meta': {
        'state.v1': {
          'group:fixture': {
            'name': 'Group',
            'members': ['peer', 'self'],
            'avatarPath': file(groupAvatar).path,
          },
        },
      },
      'calls': {
        'old-call': {'duration': 12},
      },
    }.entries) {
      final source = file('secure_storage/peerlink.${entry.key}.json');
      await source.parent.create(recursive: true);
      await source.writeAsString(jsonEncode(entry.value));
    }
    await file(
      'secure_storage/peerlink.identity.private_key.json',
    ).writeAsString('fixture-private-key');
    await file('secure_storage/peerlink.group_keys.json').writeAsString(
      jsonEncode({
        'peerlink.group_key.v2.group:fixture': base64Encode(
          List<int>.filled(32, 9),
        ),
        'peerlink.group_key_version.v2.group:fixture': 1,
      }),
    );
  }

  Map<String, Object?> message(String peer, String id, int index) => {
    'id': id,
    'peerId': peer,
    'text': 'Fixture $id',
    'incoming': true,
    'timestamp': DateTime.utc(
      2026,
      9,
      22,
    ).add(Duration(seconds: index)).toIso8601String(),
    'kind': 'text',
    'status': 'sent',
    'receiptStatus': 'delivered',
    'isRead': false,
  };

  void insert(Database db, Map<String, Object?> message) => db.execute(
    'INSERT INTO chat_messages(message_id,peer_id,timestamp_ms,payload_json) VALUES (?,?,?,?)',
    [
      message['id'],
      message['peerId'],
      DateTime.parse(message['timestamp'] as String).millisecondsSinceEpoch,
      jsonEncode(message),
    ],
  );
}
