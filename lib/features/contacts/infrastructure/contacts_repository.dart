// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/contacts/domain/contact.dart';
import 'package:peerlink/features/contacts/infrastructure/contact_name_resolver.dart';
import 'package:peerlink/features/contacts/application/contact_profile_api.dart';
import 'package:peerlink/features/profile/application/peer_display_name_api.dart';
import 'package:peerlink/features/profile/domain/peer_display_name.dart';

class ContactsRepository implements ContactProfileApi {
  final StorageService storage;

  ContactsRepository({required this.storage, PeerDisplayNameApi? displayNames})
    : _displayNames = displayNames;
  final PeerDisplayNameApi? _displayNames;
  late final PeerDisplayNameApi _contactsOnlyNames = _ContactDisplayNames(this);
  PeerDisplayNameApi get displayNames => _displayNames ?? _contactsOnlyNames;

  List<Contact> loadAll() {
    final box = storage.getContacts();
    final result = <Contact>[];
    for (final entry in box.values) {
      if (entry is! Map) {
        continue;
      }
      result.add(Contact.fromJson(Map<String, dynamic>.from(entry)));
    }
    return result;
  }

  Future<void> save(Contact contact) {
    return storage.getContacts().put(contact.peerId, contact.toJson());
  }

  Future<void> delete(String peerId) {
    return storage.getContacts().delete(peerId);
  }

  Future<bool> containsPersisted(String peerId) async =>
      await storage.getContacts().readLatest(peerId.trim()) is Map;

  bool contains(String peerId) {
    final normalized = peerId.trim();
    if (normalized.isEmpty) {
      return false;
    }
    return storage.getContacts().get(normalized) is Map;
  }

  String displayName(String? peerId, {String? fallback}) {
    if (peerId == null || peerId.isEmpty) {
      return fallback ?? 'Неизвестный контакт';
    }
    if (peerId.startsWith('group:')) return fallback ?? peerId;
    return displayNames.displayNameFor(peerId, compact: false);
  }

  int count() => storage.getContacts().values.length;

  Future<String?> readBoundedDisplayName(String peerId) async {
    final raw = await storage.getContacts().readBoundedPath([peerId]);
    final name = ContactNameResolver.resolveFromEntry(raw, peerId: peerId);
    return name == peerId ? null : name;
  }

  @override
  Iterable<String> get knownPeerIds =>
      loadAll().map((contact) => contact.peerId);
  @override
  bool hasContact(String peerId) => contains(peerId);
  @override
  String? contactDisplayNameFor(String peerId) {
    final name = ContactNameResolver.resolveFromEntry(
      storage.getContacts().get(peerId.trim()),
      peerId: peerId.trim(),
    ).trim();
    return name.isEmpty || name == peerId.trim() ? null : name;
  }

  @override
  Future<bool> applyRemoteUsername({
    required String peerId,
    required String username,
  }) async {
    final id = peerId.trim();
    if (id.isEmpty) return false;
    final raw = storage.getContacts().get(id);
    final existing = raw is Map
        ? Contact.fromJson(Map<String, dynamic>.from(raw))
        : null;
    if (existing != null &&
        existing.displayNameSource == ContactDisplayNameSource.manual &&
        existing.name.trim().isNotEmpty &&
        existing.name.trim() != id) {
      return false;
    }
    final name = username.trim();
    final updated = Contact(
      peerId: id,
      name: name.isEmpty ? id : name,
      displayNameSource: name.isEmpty
          ? ContactDisplayNameSource.peerIdFallback
          : ContactDisplayNameSource.inviteUsername,
    );
    if (existing?.name == updated.name &&
        existing?.displayNameSource == updated.displayNameSource) {
      return false;
    }
    await save(updated);
    return true;
  }

  /// Existing contact only; re-read under the shared writer lease so a manual
  /// rename from Runner is never replaced by an NSE snapshot.
  Future<void> applyBoundedRemoteUsername({
    required String peerId,
    required String username,
    required void Function() check,
  }) async {
    await storage.getContacts().updateBoundedPaths(
      [
        [peerId],
      ],
      (values) {
        check();
        final raw = values.single;
        if (raw == null) return values;
        if (raw is! Map) throw StateError('Invalid contact state');
        final contact = Contact.fromJson(Map<String, dynamic>.from(raw));
        if (contact.displayNameSource == ContactDisplayNameSource.manual &&
            contact.name.trim().isNotEmpty &&
            contact.name.trim() != peerId) {
          return values;
        }
        return [
          Contact(
            peerId: peerId,
            name: username.isEmpty ? peerId : username,
            displayNameSource: username.isEmpty
                ? ContactDisplayNameSource.peerIdFallback
                : ContactDisplayNameSource.inviteUsername,
          ).toJson(),
        ];
      },
    );
    check();
  }
}

class _ContactDisplayNames implements PeerDisplayNameApi {
  const _ContactDisplayNames(this.repository);
  final ContactsRepository repository;
  @override
  Iterable<String> get knownPeerIds => repository.storage.getContacts().keys;
  @override
  Stream<String> get updatesStream => const Stream<String>.empty();
  @override
  String displayNameFor(
    String? peerId, {
    bool compact = true,
    String? profileNameHint,
  }) => PeerDisplayName.resolve(
    peerId: peerId ?? '',
    contactName: repository.contactDisplayNameFor(peerId ?? ''),
    profileName: profileNameHint,
    compact: compact,
  );
}
