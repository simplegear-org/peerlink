import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/contacts/domain/contact.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:peerlink/features/profile/application/profile_metadata_service.dart';
import 'package:peerlink/features/profile/application/profile_transport.dart';
import 'package:peerlink/features/profile/infrastructure/settings_profile_peer_metadata_store.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';
import 'package:peerlink/features/profile/infrastructure/settings_profile_store.dart';
import 'package:peerlink/ui/state/contacts_controller.dart';

class _Transport implements ProfileTransport {
  _Transport(this.peerId);

  @override
  final String peerId;
  final sent = <({String peerId, String kind, String text})>[];
  Object? sendError;

  @override
  Future<RelayBlobDownload> downloadBlob(String blobId) =>
      Future<RelayBlobDownload>.error(UnimplementedError());

  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    final error = sendError;
    if (error != null) {
      throw error;
    }
    sent.add((peerId: peerId, kind: kind, text: text));
  }

  @override
  Future<String> uploadBlob({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    required String? mimeType,
    required Uint8List bytes,
    String? blobId,
  }) => Future<String>.error(UnimplementedError());
}

void main() {
  late Directory root;
  late StorageService storage;
  late ContactsController contacts;
  late _Transport transport;
  late ProfileMetadataService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('peerlink-profile-name-');
    await StorageService.resetForTesting();
    storage = StorageService();
    await storage.initForTesting(rootDirectory: root);
    final repository = ContactsRepository(storage: storage);
    contacts = ContactsController(
      repository: repository,
      accessControl: PeerAccessControlService(
        settingsBox: storage.getSettings(),
        contactsRepository: repository,
      ),
    )..loadIntoMemory();
    transport = _Transport('local-peer');
    service = ProfileMetadataService(
      store: SettingsProfileStore(storage: storage),
      peerMetadataStore: SettingsProfilePeerMetadataStore(storage: storage),
      peerProfiles: SettingsPeerProfileStore(storage: storage),
      transport: transport,
      contacts: contacts,
    );
    addTearDown(() async {
      await service.dispose();
      await StorageService.resetForTesting();
      await root.delete(recursive: true);
    });
  });

  test('group peers receive profile once without becoming contacts', () async {
    final events = StreamController<String>.broadcast();
    var peers = <String>['local-peer', 'peer-new', 'peer-new'];
    service.bindGroupPeers(
      updates: events.stream,
      peerIds: () => peers,
      networkReady: () => true,
    );
    service.synchronizeGroupPeers();
    events.add('group:test');
    await Future<void>.delayed(Duration.zero);
    expect(transport.sent.map((event) => event.peerId), ['peer-new']);
    expect(contacts.contacts, isEmpty);

    peers = [...peers, 'peer-next'];
    events.add('group:test');
    await Future<void>.delayed(Duration.zero);
    expect(transport.sent.map((event) => event.peerId), [
      'peer-new',
      'peer-next',
    ]);
    transport.sent.clear();
    await service.updateDisplayName('Updated name');
    await Future<void>.delayed(Duration.zero);
    expect(transport.sent.map((event) => event.peerId).toSet(), {
      'peer-new',
      'peer-next',
    });
    expect(
      transport.sent.every(
        (event) => jsonDecode(event.text)['username'] == 'Updated name',
      ),
      isTrue,
    );
    await events.close();
  });

  test('failed group bootstrap is bounded and stops on disposal', () async {
    final diagnostics = <String>[];
    await service.dispose();
    service = ProfileMetadataService(
      store: SettingsProfileStore(storage: storage),
      peerMetadataStore: SettingsProfilePeerMetadataStore(storage: storage),
      peerProfiles: SettingsPeerProfileStore(storage: storage),
      transport: transport..sendError = StateError('offline'),
      contacts: contacts,
      diagnosticLogger: diagnostics.add,
    );
    final events = StreamController<String>.broadcast();
    var ready = false;
    service.bindGroupPeers(
      updates: events.stream,
      peerIds: () => ['peer-new'],
      networkReady: () => ready,
    );
    service.synchronizeGroupPeers();
    await Future<void>.delayed(Duration.zero);
    expect(diagnostics, isEmpty);
    ready = true;
    for (var i = 0; i < 10; i++) {
      events.add('group:test');
      await Future<void>.delayed(Duration.zero);
    }
    expect(diagnostics, List.filled(3, 'profile_group_sync_failed'));
    await service.dispose();
    events.add('group:test');
    await Future<void>.delayed(Duration.zero);
    expect(diagnostics.length, 3);
    await events.close();
  });

  test('non-contact profile changes publish presentation updates', () async {
    final updates = <String>[];
    final subscription = service.updatesStream.listen(updates.add);
    await service.handleIncomingUsernameUpdate(
      'peer-new',
      jsonEncode({
        'type': 'username_update',
        'v': 1,
        'username': 'New name',
        'updatedAtMs': 200,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(updates, ['peer-new']);
    expect(contacts.contacts, isEmpty);
    await subscription.cancel();
  });

  test(
    'broadcasts username to known peers through profile transport',
    () async {
      await contacts.upsertInviteContact(peerId: 'peer-a', username: 'Old');

      await service.updateDisplayName('Alice');

      await Future<void>.delayed(Duration.zero);

      expect(transport.sent, hasLength(1));
      expect(transport.sent.single.peerId, 'peer-a');
      expect(transport.sent.single.kind, 'profileUsername');
      expect(jsonDecode(transport.sent.single.text)['username'], 'Alice');
    },
  );

  test(
    'broadcasts trimmed local about without changing contact names',
    () async {
      await contacts.upsertInviteContact(peerId: 'peer-a', username: 'Alice');

      await service.updateAbout('  Local profile  ');

      expect(service.about, 'Local profile');
      expect(contacts.contacts.single.name, 'Alice');
      await Future<void>.delayed(Duration.zero);
      expect(jsonDecode(transport.sent.single.text)['about'], 'Local profile');
    },
  );

  test(
    'keeps local profile update after best-effort broadcast failure',
    () async {
      final diagnostics = <String>[];
      service = ProfileMetadataService(
        store: SettingsProfileStore(storage: storage),
        peerMetadataStore: SettingsProfilePeerMetadataStore(storage: storage),
        peerProfiles: SettingsPeerProfileStore(storage: storage),
        transport: transport..sendError = StateError('offline'),
        contacts: contacts,
        diagnosticLogger: diagnostics.add,
      );
      await contacts.upsertInviteContact(peerId: 'peer-a', username: 'Old');

      await service.updateDisplayName('Alice');
      await Future<void>.delayed(Duration.zero);

      expect(service.displayName, 'Alice');
      expect(
        SettingsProfileStore(storage: storage).profile.displayName,
        'Alice',
      );
      expect(diagnostics, ['profile_broadcast_failed']);
    },
  );

  test(
    'updates remote invite name but preserves manual and stale state',
    () async {
      await contacts.upsertInviteContact(peerId: 'peer-a', username: 'Old');
      await service.handleIncomingUsernameUpdate(
        'peer-a',
        jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': 'Alice',
          'updatedAtMs': 200,
        }),
      );
      expect(contacts.contacts.single.name, 'Alice');
      expect(
        contacts.contacts.single.displayNameSource,
        ContactDisplayNameSource.inviteUsername,
      );

      await service.handleIncomingUsernameUpdate(
        'peer-a',
        jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': 'Stale',
          'updatedAtMs': 200,
        }),
      );
      expect(contacts.contacts.single.name, 'Alice');

      await contacts.renameContact('peer-a', 'My Alice');
      await service.handleIncomingUsernameUpdate(
        'peer-a',
        jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': 'Remote',
          'updatedAtMs': 300,
        }),
      );
      expect(contacts.contacts.single.name, 'My Alice');
    },
  );

  test(
    'stores profile update for non-contact without creating a contact',
    () async {
      await service.handleIncomingUsernameUpdate(
        'peer-new',
        jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': 'New peer',
          'updatedAtMs': 200,
        }),
      );

      expect(contacts.contacts, isEmpty);
      expect(service.profileForPeer('peer-new')?.displayName, 'New peer');
      expect(
        SettingsPeerProfileStore(
          storage: storage,
        ).profileForPeer('peer-new')?.displayName,
        'New peer',
      );
    },
  );

  test(
    'preserves remote about when a legacy username update omits it',
    () async {
      await service.handleIncomingUsernameUpdate(
        'peer-a',
        jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': 'Alice',
          'about': 'About Alice',
          'updatedAtMs': 200,
        }),
      );
      await service.handleIncomingUsernameUpdate(
        'peer-a',
        jsonEncode(<String, dynamic>{
          'type': 'username_update',
          'v': 1,
          'username': 'Alice Two',
          'updatedAtMs': 300,
        }),
      );

      final profile = service.profileForPeer('peer-a');
      expect(profile?.displayName, 'Alice Two');
      expect(profile?.about, 'About Alice');
    },
  );
}
