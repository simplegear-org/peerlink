import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/contacts/domain/contact.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/profile/application/peer_display_name_service.dart';
import 'package:peerlink/features/profile/infrastructure/stored_peer_display_names.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';
import 'package:peerlink/features/profile/domain/peer_profile.dart';

void main() {
  test('a valid contact alias does not need a profile lookup', () async {
    final service = PeerDisplayNameService(
      contactNameFor: (_) => 'Manual',
      profileNameFor: (_) => throw StateError('profile unavailable'),
    );
    expect(service.displayNameFor('peer'), 'Manual');
    await service.dispose();
  });
  test(
    'contact alias, profile, peer ID: trim, empty values and legacy placeholders',
    () async {
      String? contact;
      String? profile;
      final service = PeerDisplayNameService(
        contactNameFor: (_) => contact,
        profileNameFor: (_) => profile,
      );
      expect(service.displayNameFor(' 1234567890 '), '1234...7890');
      expect(
        service.displayNameFor('1234567890', compact: false),
        '1234567890',
      );
      profile = '  PeerLink Alice  ';
      contact = '1234567890';
      expect(service.displayNameFor('1234567890'), 'PeerLink Alice');
      contact = '  Manual Alice  ';
      expect(service.displayNameFor('1234567890'), 'Manual Alice');
      contact = '   ';
      expect(service.displayNameFor('1234567890'), 'PeerLink Alice');
      profile = '   ';
      expect(service.displayNameFor('1234567890'), '1234...7890');
      expect(service.displayNameFor(null), '?');
      expect(service.displayNameFor(''), '?');
      await service.dispose();
    },
  );

  test(
    'validated profile hint is below contact and persisted profile data',
    () async {
      String? contact;
      String? profile;
      final service = PeerDisplayNameService(
        contactNameFor: (_) => contact,
        profileNameFor: (_) => profile,
      );
      expect(
        service.displayNameFor('peer', profileNameHint: 'Invite name'),
        'Invite name',
      );
      profile = 'Latest profile';
      expect(
        service.displayNameFor('peer', profileNameHint: 'Old invite'),
        'Latest profile',
      );
      contact = 'Manual alias';
      expect(
        service.displayNameFor('peer', profileNameHint: 'Old invite'),
        'Manual alias',
      );
      await service.dispose();
    },
  );

  test(
    'profile/contact updates are peer scoped and subscriptions stop on dispose',
    () async {
      final contacts = StreamController<String>.broadcast();
      final profiles = StreamController<String>.broadcast();
      final service = PeerDisplayNameService(
        contactNameFor: (_) => null,
        profileNameFor: (_) => null,
      );
      final events = <String>[];
      final subscription = service.updatesStream.listen(events.add);
      service.bindUpdates([contacts.stream, profiles.stream]);
      contacts.add('contact-peer');
      profiles.add('profile-peer');
      await Future<void>.delayed(Duration.zero);
      expect(events, ['contact-peer', 'profile-peer']);
      await subscription.cancel();
      await service.dispose();
      contacts.add('late');
      profiles.add('late');
      await Future<void>.delayed(Duration.zero);
      expect(events, ['contact-peer', 'profile-peer']);
      await contacts.close();
      await profiles.close();
    },
  );

  test(
    'storage-only projection follows profile/rename/delete without stale chat-title fallback',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-name-policy-',
      );
      await StorageService.resetForTesting();
      final storage = StorageService();
      await storage.initForTesting(rootDirectory: root);
      final names = StoredPeerDisplayNames.create(storage);
      final contacts = ContactsRepository(
        storage: storage,
        displayNames: names,
      );
      final profiles = SettingsPeerProfileStore(storage: storage);
      addTearDown(() async {
        await names.dispose();
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      });
      await contacts.save(
        Contact(
          peerId: 'peer',
          name: 'peer',
          displayNameSource: ContactDisplayNameSource.peerIdFallback,
        ),
      );
      await profiles.save(
        const PeerProfile(
          peerId: 'peer',
          displayName: 'Profile',
          about: '',
          updatedAtMs: 1,
        ),
      );
      expect(
        contacts.displayName('peer', fallback: 'Obsolete title'),
        'Profile',
      );
      // Profile metadata never turns an unknown peer into a contact.
      await profiles.save(
        const PeerProfile(
          peerId: 'stranger',
          displayName: 'Stranger',
          about: '',
          updatedAtMs: 1,
        ),
      );
      expect(names.displayNameFor('stranger'), 'Stranger');
      expect(contacts.contains('stranger'), isFalse);
      expect(contacts.contactDisplayNameFor('stranger'), isNull);
      await contacts.save(Contact(peerId: 'peer', name: 'Manual'));
      expect(names.displayNameFor('peer'), 'Manual');
      await profiles.save(
        const PeerProfile(
          peerId: 'peer',
          displayName: 'Changed profile',
          about: '',
          updatedAtMs: 2,
        ),
      );
      expect(names.displayNameFor('peer'), 'Manual');
      await contacts.delete('peer');
      expect(names.displayNameFor('peer'), 'Changed profile');
      await profiles.save(
        const PeerProfile(
          peerId: 'peer',
          displayName: '',
          about: '',
          updatedAtMs: 3,
        ),
      );
      expect(contacts.displayName('peer', fallback: 'Obsolete title'), 'peer');
      expect(
        contacts.displayName('group:one', fallback: 'Group title'),
        'Group title',
      );
      expect(names.knownPeerIds, contains('stranger'));
    },
  );
}
