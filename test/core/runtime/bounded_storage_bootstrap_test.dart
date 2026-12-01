// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/notifications/infrastructure/settings_notification_preview_preferences.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';

class _Secrets implements SecretStore {
  final data = <String, String>{};
  final reads = <String>[];
  bool available = true;
  @override
  Future<String?> read(String key) async {
    reads.add(key);
    if (!available) throw StateError('Protected state unavailable');
    return data[key];
  }

  @override
  Future<void> write(String key, String value) async {
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    data.remove(key);
  }
}

void main() {
  late Directory root;
  late _Secrets secrets;
  late StorageService storage;
  final metrics = StorageMaintenanceMetrics();
  StorageService create() => StorageService(
    secretStore: secrets,
    rootDirectoryResolver: () async => root,
    maintenanceMetrics: metrics,
    prepareMediaTemporary: () => Directory('${root.path}/runtime').create(),
  );
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bounded-storage-');
    secrets = _Secrets();
    storage = create();
    await storage.init();
  });
  tearDown(() async {
    await storage.dispose();
    await root.delete(recursive: true);
  });
  test(
    'large unrelated dataset is absent from request snapshots; scoped writes preserve siblings',
    () async {
      await storage.getContacts().updateAll((box) {
        for (var i = 0; i < 2000; i++) {
          box['peer$i'] = {'name': 'Contact $i'};
        }
        box['selected'] = {'name': 'Local alias'};
      });
      await storage.getSettings().put('peerlink.remote_profiles.v1', {
        for (var i = 0; i < 2000; i++) 'peer$i': {'displayName': 'Profile $i'},
        'selected': {'displayName': 'Trusted profile'},
      });
      await storage.getSettings().put('sibling', 'preserve');
      await storage.dispose();
      final inventoryBefore = metrics.canonicalInventoryRuns;
      secrets.reads.clear();
      storage = create();
      await storage.initBoundedInbound(
        settingsKeys: const [],
        contactPeerIds: ['selected'],
      );
      expect(storage.getContacts().keys.toList(), ['selected']);
      expect(storage.getSettings().keys, isEmpty);
      expect(
        await ContactsRepository(
          storage: storage,
        ).readBoundedDisplayName('selected'),
        'Local alias',
      );
      expect(
        (await SettingsPeerProfileStore(
          storage: storage,
        ).readBoundedProfile('selected'))!.displayName,
        'Trusted profile',
      );
      expect(secrets.reads, isNot(contains('peerlink.group_keys')));
      expect(metrics.canonicalInventoryRuns, inventoryBefore);
      await storage.getSettings().put('new', true);
      await storage.dispose();
      storage = create();
      await storage.initLightweight();
      expect(storage.getSettings().get('sibling'), 'preserve');
      expect(storage.getSettings().get('new'), true);
      expect(storage.getContacts().keys.length, 2001);
    },
  );
  test('preview default OFF, explicit ON/OFF persists across reopen', () async {
    expect(
      SettingsNotificationPreviewPreferences(storage.getSettings()).enabled,
      false,
    );
    for (final enabled in [true, false]) {
      await SettingsNotificationPreviewPreferences(
        storage.getSettings(),
      ).setEnabled(enabled);
      await storage.dispose();
      storage = create();
      await storage.initBoundedInbound(
        settingsKeys: [SettingsNotificationPreviewPreferences.storageKey],
      );
      final preferences = SettingsNotificationPreviewPreferences(
        storage.getSettings(),
      );
      expect(preferences.enabled, enabled);
      expect(await preferences.readEnabled(), enabled);
    }
  });
  test(
    'SQL caps reject oversized selected record while sibling remains readable',
    () async {
      await storage.getContacts().put('huge', {'name': 'x' * 70000});
      await storage.getContacts().put('good', {'name': 'OK'});
      await expectLater(
        storage.getContacts().readBoundedPath(['huge']),
        throwsStateError,
      );
      expect(await storage.getContacts().readBoundedPath(['good']), {
        'name': 'OK',
      });
      expect(await storage.getContacts().readBoundedPath(['missing']), isNull);
      await expectLater(
        storage.getContacts().readBoundedPath([]),
        throwsArgumentError,
      );
    },
  );
  test(
    'migration marker missing denies bounded bootstrap before group secrets',
    () async {
      await storage.dispose();
      await File('${root.path}/migration/exclusive-ready-v2').delete();
      secrets.reads.clear();
      storage = create();
      await expectLater(
        storage.initBoundedInbound(settingsKeys: [], groupIds: ['group:g']),
        throwsStateError,
      );
      expect(secrets.reads, isNot(contains('peerlink.group_keys')));
    },
  );
  test(
    'bounded bootstrap never reads or migrates obsolete aggregate secrets',
    () async {
      await storage.dispose();
      secrets.data['peerlink.group_keys'] = 'x' * 70000;
      secrets.reads.clear();
      storage = create();
      await storage.initBoundedInbound(settingsKeys: [], groupIds: ['group:g']);
      expect(secrets.reads, isNot(contains('peerlink.group_keys')));
      expect(secrets.data['peerlink.group_keys'], 'x' * 70000);
    },
  );
  for (final state in ['BFU', 'AFU simulated denial']) {
    test('$state denies bootstrap without secret writes', () async {
      await storage.dispose();
      final before = Map<String, String>.from(secrets.data);
      secrets.available = false;
      storage = create();
      await expectLater(
        storage.initBoundedInbound(settingsKeys: []),
        throwsStateError,
      );
      expect(secrets.data, before);
      expect(() => storage.getSettings().get('x'), throwsStateError);
    });
  }
  test(
    'headless rejects legacy application source before UTF-8 decode',
    () async {
      await storage.dispose();
      final legacy = File('${root.path}/secure_storage/peerlink.settings.json');
      await legacy.writeAsBytes([0xff]);
      storage = create();
      await expectLater(
        storage.initBoundedInbound(settingsKeys: []),
        throwsStateError,
      );
      expect(await legacy.readAsBytes(), [0xff]);
    },
  );
}
