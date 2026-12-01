import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/storage_service_migrations.dart';

void main() {
  test(
    'imports a legacy mutable box once after validating file persistence',
    () async {
      final boxes = <String, Map<String, dynamic>>{
        'settings': <String, dynamic>{},
      };
      final files = <String, String>{};
      final legacy = <String, String>{
        'peerlink.settings': jsonEncode(<String, dynamic>{'theme': 'dark'}),
      };
      final migration = StorageServiceMigrations(
        boxes: boxes,
        contactsBoxName: 'contacts',
        settingsBoxName: 'settings',
        groupMetaBoxName: 'group_meta',
        groupKeysBoxName: 'group_keys',
        legacyChatsStorageKey: 'peerlink.chats',
        chatPageSize: 30,
        legacyGroupMetaSettingsKey: 'peerlink.group_meta.v1',
        legacyGroupKeysSettingsKey: 'peerlink.group_keys.v1',
        legacyGroupKeyVersionsSettingsKey: 'peerlink.group_key_versions.v1',
        groupKeyStoragePrefix: 'peerlink.group_key.v2.',
        groupKeyVersionStoragePrefix: 'peerlink.group_key_version.v2.',
        groupMetaStateKey: 'state.v1',
        boxKeyFor: (boxName) => 'peerlink.$boxName',
        readBox: (key) async => files[key],
        readLegacyBox: (key) async => legacy[key],
        deleteBox: (key) async => files.remove(key),
        deleteLegacyBox: (key) async => legacy.remove(key),
        persistBox: (boxName) async {
          files['peerlink.$boxName'] = jsonEncode(boxes[boxName]);
        },
        getChatSummary: (_) async => null,
        loadAllChatSummaries: () async => const <Map<String, dynamic>>[],
        saveChatSummaryMap: (_, _) async {},
        loadConversationHeads: () async => const <Map<String, dynamic>>[],
        readChatMessages: (_) async => const <Map<String, dynamic>>[],
        writeChatMessages: (_, _) async {},
      );

      await migration.importLegacyBoxes();

      expect(boxes['settings'], <String, dynamic>{'theme': 'dark'});
      expect(
        files['peerlink.settings'],
        jsonEncode(<String, dynamic>{'theme': 'dark'}),
      );
      expect(legacy, isEmpty);
    },
  );

  test('preserves a legacy group avatar in group metadata', () async {
    final directory = await Directory.systemTemp.createTemp(
      'peerlink-storage-migration-test-',
    );
    addTearDown(() async {
      ApplicationPersistence.resetForTesting();
      await directory.delete(recursive: true);
    });
    ApplicationPersistence.resetForTesting();
    await ApplicationPersistence.initialize(directory: directory);
    final state = CanonicalApplicationState();
    await state.openCanonical(
      legacyDirectory: directory,
      databasePath: '${directory.path}/test.sqlite',
      encryptionKey: null,
      foreground: true,
    );
    await state.writeBox(
      'peerlink.chats',
      jsonEncode(<String, dynamic>{
        'malformed-chat': 42,
        'group:team': <String, dynamic>{
          'peerId': 'group:team',
          'name': 'Team',
          'isGroup': true,
          'memberPeerIds': <String>['alice', 'bob'],
          'avatarPath': '/legacy/media/group_avatar.png',
          'messages': [
            42,
            {'peerId': 17},
            {
              'id': 'valid',
              'peerId': 'group:team',
              'timestamp': '2026-11-14T12:00:00Z',
            },
          ],
        },
      }),
    );

    final boxes = <String, Map<String, dynamic>>{
      'contacts': <String, dynamic>{},
      'settings': <String, dynamic>{},
      'group_meta': <String, dynamic>{},
      'group_keys': <String, dynamic>{},
    };
    final summaries = <String, Map<String, dynamic>>{};
    final imported = <Map<String, dynamic>>[];
    var failWrite = false;
    final migration = StorageServiceMigrations(
      boxes: boxes,
      contactsBoxName: 'contacts',
      settingsBoxName: 'settings',
      groupMetaBoxName: 'group_meta',
      groupKeysBoxName: 'group_keys',
      legacyChatsStorageKey: 'peerlink.chats',
      chatPageSize: 30,
      legacyGroupMetaSettingsKey: 'peerlink.group_meta.v1',
      legacyGroupKeysSettingsKey: 'peerlink.group_keys.v1',
      legacyGroupKeyVersionsSettingsKey: 'peerlink.group_key_versions.v1',
      groupKeyStoragePrefix: 'peerlink.group_key.v2.',
      groupKeyVersionStoragePrefix: 'peerlink.group_key_version.v2.',
      groupMetaStateKey: 'state.v1',
      boxKeyFor: (boxName) => 'peerlink.$boxName',
      readBox: state.readBox,
      readLegacyBox: (_) async => null,
      deleteBox: state.deleteBox,
      deleteLegacyBox: (_) async {},
      persistBox: (_) async {},
      getChatSummary: (peerId) async => summaries[peerId],
      loadAllChatSummaries: () async => summaries.values.toList(),
      saveChatSummaryMap: (peerId, json) async {
        summaries[peerId] = json;
      },
      loadConversationHeads: () async => const <Map<String, dynamic>>[],
      readChatMessages: (_) async => <Map<String, dynamic>>[],
      writeChatMessages: (peerId, messages) async {
        if (failWrite) {
          throw const FileSystemException('synthetic disk failure');
        }
        imported.addAll(messages);
      },
    );

    await migration.migrateLegacyChatsToSqlite();

    final groupState = boxes['group_meta']!['state.v1'] as Map;
    final group = groupState['group:team'] as Map;
    expect(group['isGroup'], isTrue);
    expect(group['avatarPath'], '/legacy/media/group_avatar.png');
    expect(imported.map((message) => message['id']), ['valid']);
    expect(await state.readBox('peerlink.chats'), isNull);

    failWrite = true;
    await state.writeBox(
      'peerlink.chats',
      jsonEncode({
        'group:team': {
          'messages': [
            {'id': 'next'},
          ],
        },
      }),
    );
    await expectLater(
      migration.migrateLegacyChatsToSqlite(),
      throwsA(isA<FileSystemException>()),
    );
    expect(await state.readBox('peerlink.chats'), isNotNull);
  });
}
