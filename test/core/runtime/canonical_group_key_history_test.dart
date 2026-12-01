// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';
import 'package:peerlink/core/runtime/group_key_promotion.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_key_delivery.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/group_transport_admission.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:sqlite3/sqlite3.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  bool failCleanup = false;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async {
    if (failCleanup) throw StateError('Injected protected-store failure');
    values.remove(key);
  }
}

class _RepairRuntime extends Fake implements GroupFlowRuntimePort {
  final controls = <String, String>{};
  @override
  String get peerId => 'owner';
  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {
    expect(kind, 'groupKey');
    controls[peerId] = text;
  }

  @override
  Future<void> sendDirectPushEvent({
    required String directPeerId,
    required String messageId,
    List<String>? relayServers,
    String? notificationType,
    String? relayServerId,
    String? relayScopeKind,
    String? relayBlobId,
    String? relayMessageId,
    Map<String, dynamic>? data,
  }) async {
    expect(data?['wakeUpOnly'], true);
  }
}

// Independent endpoint fixture: same real repository/CAS, without creating a
// second foreground ChatDatabaseService singleton in the test process.
class _CanonicalPeerKeys
    implements GroupKeyStore, AtomicGroupKeyStore, HistoricalGroupKeyStore {
  _CanonicalPeerKeys(this.history);
  final CanonicalGroupKeyStore history;
  @override
  Iterable<String> get keys => const [];
  @override
  dynamic get(String key) => null;
  @override
  Future<void> put(String key, dynamic value) => putAll({key: value});
  @override
  Future<void> putAll(Map<String, dynamic> values) =>
      history.write(values, null);
  @override
  Future<void> compareAndPutAll(
    Map<String, dynamic> expected,
    Map<String, dynamic> values,
  ) => history.write(values, expected);
  @override
  Future<void> delete(String key) => throw UnimplementedError();
  @override
  Future<({String keyBase64, int version})?> readCurrent(String groupId) =>
      history.readCurrent(groupId);
  @override
  Future<String?> readVersion(String groupId, int version) =>
      history.readVersion(groupId, version);
  @override
  Future<List<String>> readCandidates(String groupId) =>
      history.readCandidates(groupId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Secrets secrets;
  late StorageService storage;
  StorageService create() => StorageService(
    secretStore: secrets,
    rootDirectoryResolver: () async => root,
  );
  CanonicalGroupKeyStore history() => CanonicalGroupKeyStore(
    '${root.path}/${CanonicalDatabase.relativePath}',
    secrets.values[CanonicalDatabase.keyName]!,
  );
  Database database() {
    final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    db.execute('PRAGMA foreign_keys=ON');
    return db;
  }

  String key(int n) => base64Encode(List.filled(32, n));
  Map<String, dynamic> pair(String id, int version, String value) => {
    '${CanonicalGroupKeyStore.keyPrefix}$id': value,
    '${CanonicalGroupKeyStore.versionPrefix}$id': version,
  };
  Future<GroupKeyService> keys() async {
    final service = GroupKeyService.forSecretStateBox(storage.getGroupKeys());
    await service.initialize();
    return service;
  }

  Future<void> reopen() async {
    await storage.dispose();
    storage = create();
    await storage.init();
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canonical-group-history-');
    secrets = _Secrets();
    storage = create();
    await storage.init();
  });
  tearDown(() async {
    await storage.dispose();
    await root.delete(recursive: true);
  });

  test(
    'owner and two admins converge on exact ACKs across three rotations',
    () async {
      const moderators = {'owner', 'admin-a', 'admin-b'};
      const members = {...moderators, 'alice', 'bob'};
      final peers = <String, CanonicalGroupKeyStore>{};
      for (final peer in members) {
        final path = '${root.path}/$peer-fixture.sqlite';
        final db = sqlite3.open(path);
        db.close();
        final ledger = CanonicalGroupKeyStore(path, 'cf' * 32);
        await ledger.prepare();
        await ledger.checkpoint('complete');
        peers[peer] = ledger;
      }
      final now = DateTime.utc(2030).millisecondsSinceEpoch;
      var version = 0;
      for (final issuer in moderators) {
        version++;
        final value = key(version);
        final fingerprint = groupKeyFingerprint(value);
        final issuerStore = peers[issuer]!;
        await issuerStore.commitRotation(
          'g',
          version == 1 ? null : version - 1,
          version == 1 ? null : key(version - 1),
          version,
          value,
          issuer,
          members,
        );
        expect((await issuerStore.progress('g', members)).confirmed, 1);
        final online = {...members}..remove(issuer);
        final ownerOffline = issuer == 'admin-b';
        if (ownerOffline) online.remove('owner');

        Future<void> install(String peer) async {
          final recipient = peers[peer]!;
          await recipient.write(pair('g', version, value), null);
          await recipient.verifyAndOweAck(
            (
              groupId: 'g',
              version: version,
              peer: issuer,
              fingerprint: fingerprint,
              ack: true,
            ),
            value,
            issuedMembers: members.toList(),
            localPeer: peer,
            localModerator: moderators.contains(peer),
            observedMembers: members,
            otherModerators: moderators,
          );
        }

        Future<void> transfer(String peer) async {
          final recipient = peers[peer]!;
          final due = (await recipient.due(
            now,
            acksOnly: true,
          )).where((item) => item.version == version);
          expect(
            due.map((item) => item.peer),
            unorderedEquals(moderators.difference({peer})),
          );
          for (final item in due) {
            final target = peers[item.peer]!;
            final receipt = (
              groupId: 'g',
              version: version,
              peer: peer,
              fingerprint: fingerprint,
              ack: false,
            );
            expect(
              await target.recordAck(receipt, activeMember: true),
              isNot(KeyAckResult.rejected),
            );
            expect(
              await target.recordAck(receipt, activeMember: true),
              isNot(KeyAckResult.rejected),
            );
            final claim = await recipient.claim(item, now);
            expect(await recipient.claim(item, now), isNull);
            await recipient.finish(item, claim!, queued: true);
          }
        }

        // Alice reaches all moderators before some have received their key.
        await install('alice');
        await transfer('alice');
        for (final peer in online.difference({'alice'})) {
          await install(peer);
          await transfer(peer);
        }
        if (ownerOffline) {
          expect((await issuerStore.progress('g', members)).confirmed, 4);
          final owner = peers['owner']!;
          peers['owner'] = CanonicalGroupKeyStore(
            owner.path,
            owner.databaseKey,
          );
          await install('owner');
          await transfer('owner');
        }
        for (final peer in moderators) {
          expect(await peers[peer]!.progress('g', members), (
            version: version,
            members: 5,
            confirmed: 5,
          ));
        }
      }
    },
  );

  test(
    'rotation freezes grants and fanout before enqueue, revocation survives rejoin',
    () async {
      final service = await keys();
      Future<GroupKeyRotationResult> rotate(Set<String> members) =>
          service.rotateGroupKey('g', issuer: 'admin', members: members);
      final first = await rotate({'admin', 'owner', 'alice'});
      final ledger = history();
      expect(await ledger.authorizedKey('g', 1, 'alice'), first.keyBase64);
      expect(await ledger.authorizedKey('g', 1, 'new'), isNull);
      final obligations = await ledger.due(
        DateTime.now().millisecondsSinceEpoch,
      );
      expect(
        obligations.map((i) => i.peer),
        unorderedEquals(['owner', 'alice']),
      );
      final alice = obligations.firstWhere((i) => i.peer == 'alice');
      final t = DateTime.now().millisecondsSinceEpoch;
      final attempts = await Future.wait([
        ledger.claim(alice, t),
        ledger.claim(alice, t),
      ]);
      expect(attempts.whereType<int>().length, 1);
      await ledger.finish(alice, 1, queued: true);
      expect(
        (await ledger.progress('g', {'admin', 'owner', 'alice'})).confirmed,
        1,
      );
      await reopen();
      expect(await history().authorizedKey('g', 1, 'alice'), first.keyBase64);
      expect(
        await history().due(t + const Duration(days: 31).inMilliseconds),
        contains(alice),
      );
      expect(await history().confirm(alice), true);
      expect(await history().confirm(alice), false);
      expect(
        (await history().progress('g', {'admin', 'owner', 'alice'})).confirmed,
        2,
      );
      final current = await keys();
      await history().expectRoster('g', {'admin', 'owner', 'new'});
      expect(await history().admits('g', 1, {'admin', 'owner', 'new'}), false);
      final second = await current.rotateGroupKey(
        'g',
        issuer: 'admin',
        members: {'admin', 'owner', 'new'},
      );
      expect(second.version, 2);
      expect(await history().admits('g', 2, {'admin', 'owner', 'new'}), true);
      expect(await history().authorizedKey('g', 2, 'alice'), isNull);
      expect(await history().authorizedKey('g', 1, 'new'), isNull);
      expect(await history().confirm(alice), false);
      expect(
        (await history().progress('g', {'admin', 'owner', 'new'})).confirmed,
        1,
      );
      await history().expectRoster('g', {'admin', 'owner', 'new', 'alice'});
      await current.rotateGroupKey(
        'g',
        issuer: 'admin',
        members: {'admin', 'owner', 'new', 'alice'},
      );
      expect(await history().authorizedKey('g', 1, 'alice'), isNull);
      expect(await history().readVersion('g', 1), first.keyBase64);
      expect(await history().authorizedKey('g', 99, 'alice'), isNull);
      expect((await history().readCurrent('g'))?.version, 3);
    },
  );

  test(
    'exact read-back creates restartable ACK; conflicts never create one',
    () async {
      final ledger = history();
      final fp = ChatGroupFlowService.keyFingerprint(key(1));
      final receipt = (
        groupId: 'g',
        version: 1,
        peer: 'admin',
        fingerprint: fp,
        ack: true,
      );
      await expectLater(
        ledger.verifyAndOweAck(receipt, key(1)),
        throwsStateError,
      );
      await ledger.write(pair('g', 2, key(2)), null);
      await ledger.write(pair('g', 1, key(1)), null);
      await expectLater(
        ledger.verifyAndOweAck(receipt, key(9)),
        throwsStateError,
      );
      expect(await ledger.due(0), isEmpty);
      expect(await ledger.authorizedKey('g', 1, 'peer'), isNull);
      await ledger.verifyAndOweAck(
        receipt,
        key(1),
        issuedMembers: ['peer', 'admin'],
        localPeer: 'peer',
      );
      await reopen();
      final restored = history();
      expect(await restored.due(0), [receipt]);
      final clock = DateTime.utc(2026, 11, 25).millisecondsSinceEpoch;
      final failed = await restored.claim(receipt, clock);
      await restored.finish(receipt, failed!, queued: false);
      expect(await restored.due(clock), isEmpty);
      final claim = await restored.claim(
        receipt,
        clock + const Duration(minutes: 1).inMilliseconds,
      );
      await restored.finish(receipt, claim!, queued: true);
      await reopen();
      final future = clock + const Duration(days: 31).inMilliseconds;
      expect(await restored.due(future), isEmpty);
      await restored.verifyAndOweAck(receipt, key(1));
      await restored.verifyAndOweAck(receipt, key(1));
      expect(await restored.due(future), [receipt]);
      await expectLater(
        restored.verifyAndOweAck(
          receipt,
          key(1),
          issuedMembers: ['peer', 'admin', 'late'],
          localPeer: 'peer',
        ),
        throwsStateError,
      );
      expect(await restored.authorizedKey('g', 1, 'late'), isNull);
      expect((await restored.readCurrent('g'))?.version, 2);
      expect(
        await restored.confirm((
          groupId: 'g',
          version: 1,
          peer: 'late',
          fingerprint: fp,
          ack: false,
        )),
        false,
      );
      expect(
        await restored.confirm((
          groupId: 'g',
          version: 1,
          peer: 'admin',
          fingerprint: 'wrong',
          ack: false,
        )),
        false,
      );
      expect(
        (await restored.progress('g', {'peer', 'admin'})).confirmed,
        isNull,
      );
    },
  );

  test(
    'legacy ACK states and original epoch schema preserve the key on upgrade',
    () async {
      final ledger = history();
      final receipt = (
        groupId: 'g',
        version: 1,
        fingerprint: groupKeyFingerprint(key(1)),
        peer: 'admin',
        ack: true,
      );
      await ledger.write(pair('g', 1, key(1)), null);
      await ledger.verifyAndOweAck(
        receipt,
        key(1),
        localPeer: 'owner',
        issuedMembers: ['admin', 'owner'],
        otherModerators: {'owner'},
      );
      final db = database();
      db.execute('ALTER TABLE group_key_epoch DROP COLUMN receiver_moderator');
      db.execute('ALTER TABLE group_key_epoch DROP COLUMN receiver');
      db.execute(
        "UPDATE group_key_delivery SET state='confirmed',next_attempt=9999999999999",
      );
      db.close();
      await reopen();
      expect(await history().readVersion('g', 1), key(1));
      expect(await history().epochMembers('g', 1, 'admin'), ['admin', 'owner']);
      expect(await history().due(0), isEmpty);
      await history().verifyAndOweAck(receipt, key(1));
      expect(await history().due(0), [receipt]);
      await history().expectRoster('g', {'owner'});
      expect(await history().owesAck(receipt), isFalse);
      await history().verifyAndOweAck(receipt, key(1));
      expect(
        await history().due(DateTime.utc(2030).millisecondsSinceEpoch),
        isEmpty,
      );
    },
  );

  test(
    'early distributed ACKs survive restart and require an independently granted epoch',
    () async {
      final ledger = history();
      final receipt = (
        groupId: 'g',
        version: 2,
        fingerprint: groupKeyFingerprint(key(2)),
        peer: 'new',
        ack: false,
      );
      final before = {'admin', 'owner', 'alice'};
      final after = {...before, 'new'};
      await ledger.write(pair('g', 1, key(1)), null);
      await ledger.expectRoster('g', before);
      expect(
        await ledger.recordAck(receipt, activeMember: false),
        KeyAckResult.deferred,
      );
      await ledger.recordAck((
        groupId: 'g',
        version: 2,
        fingerprint: receipt.fingerprint,
        peer: 'outsider',
        ack: false,
      ), activeMember: false);
      expect(await ledger.authorizedKey('g', 2, 'new'), isNull);
      await reopen();
      await ledger.write(pair('g', 2, key(2)), null);
      await ledger.verifyAndOweAck(
        (
          groupId: 'g',
          version: 2,
          fingerprint: receipt.fingerprint,
          peer: 'admin',
          ack: true,
        ),
        key(2),
        localPeer: 'owner',
        localModerator: true,
        issuedMembers: after.toList(),
        observedMembers: before,
      );
      expect(await ledger.authorizedKey('g', 2, 'new'), isNull);
      expect(
        await ledger.recordAck(receipt, activeMember: false),
        KeyAckResult.deferred,
      );
      await ledger.expectRoster(
        'g',
        after,
        previousMembers: before,
        membershipVersion: 2,
      );
      expect((await ledger.progress('g', after)).confirmed, 3);
      expect(await ledger.authorizedKey('g', 1, 'new'), isNull);
      expect(await ledger.authorizedKey('g', 2, 'outsider'), isNull);
      final due = DateTime.now()
          .add(const Duration(hours: 2))
          .millisecondsSinceEpoch;
      final followup = (await ledger.due(
        due,
      )).singleWhere((entry) => !entry.ack);
      expect(followup.peer, 'alice');
      final claim = await ledger.claim(followup, due);
      await ledger.finish(followup, claim!, queued: true);
      expect(
        await ledger.due(due + const Duration(days: 31).inMilliseconds),
        isNot(contains(followup)),
      );
      expect((await ledger.progress('g', after)).confirmed, 3);
    },
  );

  test(
    'five membership epochs retain local history and freeze each grant',
    () async {
      final ledger = history();
      final roster = [
        {'owner', 'admin', 'A'},
        {'owner', 'admin', 'A', 'B'},
        {'owner', 'admin', 'A', 'B', 'C'},
        {'owner', 'admin', 'B', 'C'},
        {'owner', 'admin', 'A', 'B', 'C'},
      ];
      for (var index = 0; index < roster.length; index++) {
        if (index > 0) {
          await ledger.expectRoster(
            'g',
            roster[index],
            previousMembers: roster[index - 1],
          );
        }
        await ledger.commitRotation(
          'g',
          index == 0 ? null : index,
          index == 0 ? null : key(index),
          index + 1,
          key(index + 1),
          'admin',
          roster[index],
        );
      }
      for (final (version, peer) in [
        (1, 'B'),
        (1, 'C'),
        (2, 'C'),
        (1, 'A'),
        (2, 'A'),
        (3, 'A'),
        (4, 'A'),
      ]) {
        expect(await ledger.authorizedKey('g', version, peer), isNull);
      }
      expect(await ledger.authorizedKey('g', 2, 'B'), key(2));
      expect(await ledger.authorizedKey('g', 5, 'A'), key(5));
      expect(await ledger.authorizedKey('g', 99, 'owner'), isNull);
      expect((await ledger.readCurrent('g'))?.version, 5);
      for (var version = 1; version <= 5; version++) {
        expect(await ledger.readVersion('g', version), key(version));
      }
    },
  );

  test(
    'confirmed removal survives restart before rotation and refuses stale publication',
    () async {
      final ledger = history();
      final before = {'admin', 'owner', 'alice'};
      final after = {'admin', 'owner'};
      await ledger.commitRotation('g', null, null, 1, key(1), 'admin', before);
      final codec = ChatOutboundCodec(localPeerIdProvider: () => 'admin');
      GroupTransportAdmission admission(Set<String> members) =>
          GroupTransportAdmission(
            storage.getGroupKeys(),
            codec,
            (_) async => {
              'memberPeerIds': members.toList(),
              'ownerPeerId': 'owner',
              'adminPeerIds': ['admin'],
            },
            'admin',
          );
      final crypto = GroupMessageCryptoService(
        groupKeyService: await keys(),
        securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
      );
      final text = (await crypto.encryptGroupText(
        groupId: 'g',
        plainText: 'test',
      ))!;
      expect(
        await admission(before).allows('g', {'text': text}, ['owner', 'alice']),
        isTrue,
      );
      await ledger.blockPublication('g', previousMembers: before);
      await expectLater(
        ledger.expectRoster('g', before, previousMembers: before),
        throwsStateError,
      );
      final change = (
        groupId: 'g',
        actor: 'admin',
        before: before,
        members: after,
        adding: false,
        changed: ['alice'],
        version: null as int?,
      );
      await ledger.recordConfirmedMembership(change);
      await reopen();
      final pending = (await history().pendingMemberships('admin')).single;
      expect(pending.adding, isFalse);
      expect(pending.changed, ['alice']);
      expect(
        await admission(before).allows('g', {'text': text}, ['owner', 'alice']),
        isFalse,
      );
      expect(await history().authorizedKey('g', 1, 'alice'), isNull);
      await history().commitRotation(
        'g',
        1,
        key(1),
        2,
        key(2),
        'admin',
        after,
        requirePending: true,
      );
      await reopen();
      expect((await history().pendingMemberships('admin')).single.version, 2);
      expect(await history().admits('g', 2, after), isTrue);
      expect(
        await admission(after).allows('g', {'text': text}, ['owner']),
        isFalse,
      );
      await expectLater(
        history().expectRoster(
          'g',
          before,
          previousMembers: after,
          membershipVersion: 1,
        ),
        throwsStateError,
      );
      expect(await history().admits('g', 2, after), isTrue);
    },
  );

  test(
    'SQLCipher CAS rejects stale moderator and membership at commit',
    () async {
      final ledger = history();
      final roster = {'owner', 'admin', 'member'};
      final admission = (
        owner: 'owner',
        members: roster,
        admins: {'admin'},
        revision: 1,
      );
      Future<void> persistAuthority(
        int revision,
        Set<String> members,
        Set<String> admins,
      ) => storage.getGroupMeta().put('state.v1', {
        'g': {
          'isGroup': true,
          'ownerPeerId': 'owner',
          'memberPeerIds': members.toList(),
          'adminPeerIds': admins.toList(),
          'delegationVersion': revision,
        },
      });

      await persistAuthority(1, roster, {'admin'});
      await ledger.commitRotation(
        'g',
        null,
        null,
        1,
        key(1),
        'owner',
        roster,
        authority: admission,
      );
      Future<void> staleRotation(String issuer) => expectLater(
        ledger.commitRotation(
          'g',
          1,
          key(1),
          2,
          key(2),
          issuer,
          roster,
          authority: admission,
        ),
        throwsA(
          isA<CanonicalGroupKeyException>().having(
            (error) => error.diagnosticReason,
            'reason',
            DiagnosticReason.groupKeyRepairMembershipChanged,
          ),
        ),
      );

      await persistAuthority(2, roster, {});
      await staleRotation('admin');
      await persistAuthority(3, {'owner', 'admin'}, {'admin'});
      await staleRotation('owner');
      expect(await ledger.readVersion('g', 2), isNull);
      expect(await ledger.readCurrent('g'), (keyBase64: key(1), version: 1));
    },
  );

  test(
    'epoch issuer owes a newly appointed moderator an idempotent durable ACK',
    () async {
      final roster = {'owner', 'new-admin', 'member'};
      final ledger = history();
      await ledger.commitRotation('g', null, null, 1, key(1), 'owner', roster);
      final ack = (
        groupId: 'g',
        version: 1,
        fingerprint: groupKeyFingerprint(key(1)),
        peer: 'new-admin',
        ack: true,
      );
      await ledger.oweCurrentAcks('g', 'owner', roster, {
        'new-admin',
        'outsider',
      });
      await ledger.oweCurrentAcks('g', 'owner', roster, {'new-admin'});
      await reopen();
      expect(
        await history().due(
          DateTime.now().millisecondsSinceEpoch,
          acksOnly: true,
        ),
        [ack],
      );
      expect(await history().owesAck(ack), isTrue);
      expect(
        await history().owesAck((
          groupId: ack.groupId,
          version: ack.version,
          fingerprint: ack.fingerprint,
          peer: 'outsider',
          ack: true,
        )),
        isFalse,
      );
    },
  );

  for (final otherModerator in ['owner', 'admin-a']) {
    test('concurrent $otherModerator and admin-b commit one epoch', () async {
      final before = {'owner', 'admin-a', 'admin-b'};
      await history().commitRotation(
        'g',
        null,
        null,
        1,
        key(1),
        'owner',
        before,
      );
      Future<bool> tryCommit(String admin, int material) async {
        try {
          await history().commitRotation(
            'g',
            1,
            key(1),
            2,
            key(material),
            admin,
            before,
          );
          return true;
        } on CanonicalGroupKeyException catch (error) {
          expect(
            error.diagnosticReason,
            DiagnosticReason.groupKeyCurrentChanged,
          );
          return false;
        }
      }

      final results = await Future.wait([
        tryCommit(otherModerator, 2),
        tryCommit('admin-b', 3),
      ]);
      expect(results.where((ok) => ok), hasLength(1));
      expect(
        (await history().readCurrent('g'))!.keyBase64,
        key(results.first ? 2 : 3),
      );
      expect((await history().progress('g', before)).confirmed, 1);
    });
  }

  test(
    'authorized historical recovery sends exact material and leaves current unchanged',
    () async {
      final service = await keys();
      final facade = _RepairRuntime();
      final codec = ChatOutboundCodec(localPeerIdProvider: () => facade.peerId);
      final flow = ChatGroupFlowService(
        facade: facade,
        groupKeyService: service,
        outboundCodec: codec,
        nextLocalMessageId: () => 'wake',
      );
      final group = Chat(
        peerId: 'g',
        name: 'group',
        isGroup: true,
        ownerPeerId: 'owner',
        memberPeerIds: ['owner', 'member'],
      );
      final first = await flow.rotateGroupKeyLocally(group);
      group.memberPeerIds = ['owner', 'member', 'new'];
      await flow.rotateGroupKeyLocally(group);
      expect(
        await flow.resendCurrentGroupKey(
          group,
          recipientPeerId: 'new',
          requestedKeyVersion: 1,
        ),
        false,
      );
      expect(
        await flow.resendCurrentGroupKey(
          group,
          recipientPeerId: 'member',
          requestedKeyVersion: 99,
        ),
        false,
      );
      expect(
        await flow.resendCurrentGroupKey(
          group,
          recipientPeerId: 'member',
          requestedKeyVersion: 1,
        ),
        true,
      );
      final sent = codec.decodeGroupKeyPayload(facade.controls['member']!)!;
      expect(sent['groupKey'], first.keyBase64);
      expect(sent['keyVersion'], 1);
      expect(sent['requestAck'], true);
      expect((await history().readCurrent('g'))?.version, 2);
    },
  );

  test(
    'fresh SQLCipher, current FK, exact missing version and zero legacy',
    () async {
      await history().requireComplete();
      expect(await history().readVersion('absent', 1), isNull);
      expect(await history().snapshot(), isEmpty);
      final db = database();
      try {
        expect(db.select('PRAGMA cipher_version'), isNotEmpty);
        expect(
          () => db.execute("INSERT INTO group_key_current VALUES('x',1)"),
          throwsA(isA<SqliteException>()),
        );
      } finally {
        db.close();
      }
      for (final alias in GroupKeyPromotion.aliases) {
        expect(secrets.values[alias], isNull);
      }
      final header = await File(
        '${root.path}/${CanonicalDatabase.relativePath}',
      ).openRead(0, 16).fold<List<int>>([], (a, b) => [...a, ...b]);
      expect(header, isNot(utf8.encode('SQLite format 3\u0000')));
    },
  );

  test(
    'complete profile promotes aggregate and recovery versions without chat migration',
    () async {
      secrets.values['peerlink.group_keys'] = jsonEncode({
        ...pair('group:a', 3, key(3)),
        ...pair('group:b', 2, key(4)),
      });
      secrets.values['peerlink.group_keys.recovery.v1'] = jsonEncode({
        'group:a': {'1': key(1), '2': key(2)},
      });
      await reopen();
      expect(await history().readVersion('group:a', 1), key(1));
      expect(await history().readVersion('group:a', 2), key(2));
      expect((await keys()).keyVersionForGroup('group:a'), 3);
      expect(await history().readVersion('group:b', 2), key(4));
      for (final alias in GroupKeyPromotion.aliases) {
        expect(secrets.values[alias], isNull);
      }
      await reopen();
      expect(await history().readVersion('group:a', 1), key(1));
    },
  );

  test(
    'complete profile promotes active legacy JSON and preserves newer canonical history',
    () async {
      await history().write(pair('g', 3, key(3)), null);
      final file = File('${root.path}/secure_storage/peerlink.group_keys.json');
      await file.writeAsString(jsonEncode(pair('g', 1, key(1))));
      await reopen();
      expect(await history().readVersion('g', 1), key(1));
      expect(await history().readVersion('g', 3), key(3));
      expect((await history().readCurrent('g'))!.version, 3);
      expect(await file.exists(), false);
    },
  );

  test(
    'fresh migration preserves both platform and file rotations before cleanup',
    () async {
      await storage.dispose();
      // A second isolated fresh root models a pre-canonical installation.
      final oldRoot = root;
      root = Directory('${oldRoot.path}/legacy-profile');
      secrets.values.clear();
      final file = File('${root.path}/secure_storage/peerlink.group_keys.json');
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(pair('g', 1, key(1))));
      secrets.values['peerlink.group_keys'] = jsonEncode(pair('g', 3, key(3)));
      storage = create();
      try {
        await storage.init();
        expect(await history().readVersion('g', 1), key(1));
        expect(await history().readVersion('g', 3), key(3));
        expect((await history().readCurrent('g'))!.version, 3);
      } finally {
        await storage.dispose();
        root = oldRoot;
        storage = create();
      }
    },
  );

  test(
    'complete profile promotes known historical group JSON without history import',
    () async {
      await history().write(pair('g', 3, key(3)), null);
      final historical = Directory('${root.path}.pre-migration-v1');
      final file = File(
        '${historical.path}/secure_storage/peerlink.group_keys.json',
      );
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(pair('g', 1, key(1))));
      try {
        await reopen();
        expect(await history().readVersion('g', 1), key(1));
        expect((await history().readCurrent('g'))!.version, 3);
        expect(await file.exists(), false);
      } finally {
        if (await historical.exists()) await historical.delete(recursive: true);
      }
    },
  );

  test(
    'v1 aliases, settings and per-group settings preserve all available versions',
    () async {
      secrets.values[GroupKeyPromotion.legacyKeys] = jsonEncode({
        'group:a': key(2),
      });
      secrets.values[GroupKeyPromotion.legacyVersions] = jsonEncode({
        'group:a': 2,
      });
      await storage.getSettings().put(GroupKeyPromotion.legacyKeys, {
        'group:a': key(1),
      });
      await storage.getSettings().put(GroupKeyPromotion.legacyVersions, {
        'group:a': 1,
      });
      await storage.getSettings().updateAll(
        (box) => box.addAll(pair('group:b', 4, key(4))),
      );
      await reopen();
      expect(await history().readVersion('group:a', 1), key(1));
      expect(await history().readVersion('group:a', 2), key(2));
      expect(await history().readVersion('group:b', 4), key(4));
      expect(storage.getSettings().get(GroupKeyPromotion.legacyKeys), isNull);
      expect(
        storage.getSettings().get('${CanonicalGroupKeyStore.keyPrefix}group:b'),
        isNull,
      );
    },
  );

  for (final (index, invalid) in [
    'corrupt',
    base64Encode(List.filled(31, 0)),
    base64Encode(List.filled(33, 0)),
  ].indexed) {
    test(
      'corrupt/wrong-size source preserved; no readiness case $index',
      () async {
        final source = jsonEncode(pair('group:a', 1, invalid));
        secrets.values['peerlink.group_keys'] = source;
        await storage.dispose();
        storage = create();
        await expectLater(storage.init(), throwsStateError);
        expect(secrets.values['peerlink.group_keys'], source);
        await expectLater(
          storage.getGroupKeys().putAll(pair('g', 1, key(1))),
          throwsStateError,
        );
      },
    );
  }
  test('missing version is not guessed for per-group storage', () async {
    final source = jsonEncode({'${CanonicalGroupKeyStore.keyPrefix}g': key(1)});
    secrets.values['peerlink.group_keys'] = source;
    await storage.dispose();
    storage = create();
    await expectLater(storage.init(), throwsStateError);
    expect(secrets.values['peerlink.group_keys'], source);
  });

  test('v1 without version retains documented legacy v1 default', () async {
    secrets.values[GroupKeyPromotion.legacyKeys] = jsonEncode({'g': key(1)});
    await reopen();
    expect(await history().readVersion('g', 1), key(1));
  });

  test(
    'cleanup failure resumes committed history, blocks background until complete',
    () async {
      final source = jsonEncode(pair('g', 2, key(2)));
      secrets.values['peerlink.group_keys'] = source;
      secrets.failCleanup = true;
      await storage.dispose();
      storage = create();
      await expectLater(storage.init(), throwsStateError);
      expect(await history().readVersion('g', 2), key(2));
      expect(secrets.values['peerlink.group_keys'], source);
      await storage.dispose();
      storage = create();
      await expectLater(
        storage.initBoundedInbound(settingsKeys: []),
        throwsStateError,
      );
      secrets.failCleanup = false;
      await reopen();
      expect(secrets.values['peerlink.group_keys'], isNull);
      expect(await history().readVersion('g', 2), key(2));
    },
  );

  test(
    'conflicting promotion rolls back every inserted group and preserves source',
    () async {
      await storage.getGroupKeys().putAll(pair('existing', 1, key(1)));
      final source = jsonEncode({
        ...pair('new', 1, key(3)),
        ...pair('existing', 1, key(2)),
      });
      secrets.values['peerlink.group_keys'] = source;
      await storage.dispose();
      storage = create();
      await expectLater(storage.init(), throwsStateError);
      expect(await history().readVersion('new', 1), isNull);
      expect(await history().readVersion('existing', 1), key(1));
      expect(secrets.values['peerlink.group_keys'], source);
    },
  );

  test(
    'v1 v2 v3, legacy text and all media kinds decrypt after reopen',
    () async {
      var service = await keys();
      var crypto = GroupMessageCryptoService(
        groupKeyService: service,
        securePayloadPrefix: 'secure:',
      );
      final first = await service.ensureGroupKey('g');
      final text = await crypto.encryptGroupText(
        groupId: 'g',
        plainText: 'old text',
      );
      final blobs = <String, Uint8List>{};
      for (final kind in ['photo', 'video', 'voice', 'audio', 'file']) {
        blobs[kind] = (await crypto.encryptGroupBytes(
          groupId: 'g',
          plainBytes: Uint8List.fromList(utf8.encode(kind)),
        ))!;
      }
      await service.rotateGroupKey('g');
      await service.rotateGroupKey('g');
      final newest = await crypto.encryptGroupText(
        groupId: 'g',
        plainText: 'new text',
      );
      await reopen();
      service = await keys();
      crypto = GroupMessageCryptoService(
        groupKeyService: service,
        securePayloadPrefix: 'secure:',
      );
      expect(await service.loadKey('g', 1), first);
      expect(service.keyVersionForGroup('g'), 3);
      expect(await crypto.decryptGroupText(text!), 'old text');
      expect(
        await crypto.decryptGroupBytes(
          groupId: 'g',
          encryptedBytes: Uint8List.fromList(
            utf8.encode(text.substring('secure:'.length)),
          ),
        ),
        utf8.encode('old text'),
      );
      expect(await crypto.decryptGroupText(newest!), 'new text');
      for (final blob in blobs.entries) {
        expect(
          await crypto.decryptGroupBytes(
            groupId: 'g',
            encryptedBytes: blob.value,
          ),
          utf8.encode(blob.key),
        );
      }
    },
  );

  test(
    'large historical encrypted attachment uses isolate and canonical PLM1',
    () async {
      final service = await keys();
      final crypto = GroupMessageCryptoService(
        groupKeyService: service,
        securePayloadPrefix: 's:',
      );
      await service.ensureGroupKey('g');
      final plain = Uint8List.fromList(List.generate(300000, (i) => i % 251));
      final encrypted = (await crypto.encryptGroupBytes(
        groupId: 'g',
        plainBytes: plain,
      ))!;
      await service.rotateGroupKey('g');
      await service.rotateGroupKey('g');
      final decoded = (await crypto.decryptGroupBytes(
        groupId: 'g',
        encryptedBytes: encrypted,
      ))!;
      final path = await storage.saveMediaBytes(
        peerId: 'g',
        messageId: 'old-photo',
        fileName: 'photo.jpg',
        bytes: decoded,
      );
      await service.rotateGroupKey('g');
      final lease = (await storage.acquireMedia(path))!;
      try {
        expect(await File(lease.path).readAsBytes(), plain);
      } finally {
        await lease.release();
      }
    },
  );

  test(
    'replay, same-version conflict, historical recovery and monotonic current',
    () async {
      final service = await keys();
      await service.applyIncomingGroupKey(
        groupId: 'g',
        groupKeyBase64: key(3),
        keyVersion: 3,
      );
      expect(
        await service.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: key(3),
          keyVersion: 3,
        ),
        false,
      );
      await expectLater(
        service.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: key(4),
          keyVersion: 3,
        ),
        throwsStateError,
      );
      expect(
        await service.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: key(1),
          keyVersion: 1,
        ),
        true,
      );
      expect(service.keyVersionForGroup('g'), 3);
      expect(await service.loadKey('g', 1), key(1));
      expect(await service.loadKey('g', 2), isNull);
      expect(
        await service.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: key(1),
          keyVersion: 0,
        ),
        false,
      );
    },
  );

  test(
    'canonical mutation classifies conflict and stale current without raw error',
    () async {
      await history().write(pair('g', 1, key(1)), null);
      for (final item in [
        (pair('g', 1, key(2)), null, DiagnosticReason.groupKeyVersionConflict),
        (
          pair('g', 2, key(2)),
          pair('g', 1, key(9)),
          DiagnosticReason.groupKeyCurrentChanged,
        ),
      ]) {
        await expectLater(
          history().write(item.$1, item.$2),
          throwsA(
            isA<CanonicalGroupKeyException>()
                .having((e) => e.diagnosticReason, 'reason', item.$3)
                .having(
                  (e) => e.message,
                  'safe message',
                  'Canonical group key operation failed',
                ),
          ),
        );
      }
      expect(await history().readCurrent('g'), (keyBase64: key(1), version: 1));
      expect(await history().readVersion('g', 2), isNull);
    },
  );

  test(
    'owner repair reconciles three canonical clients and preserves existing keys',
    () async {
      final owner = await keys();
      await owner.applyIncomingGroupKey(
        groupId: 'g',
        groupKeyBase64: key(4),
        keyVersion: 4,
      );
      final peers = <String, GroupKeyService>{};
      final histories = <String, CanonicalGroupKeyStore>{};
      for (final peer in ['android', 'ios']) {
        final peerRoot = await Directory.systemTemp.createTemp(
          'group-repair-peer-',
        );
        addTearDown(() async {
          await peerRoot.delete(recursive: true);
        });
        final databaseKey = peer == 'android' ? 'ab' * 32 : 'cd' * 32;
        final db = sqlite3.open('${peerRoot.path}/keys.sqlite');
        try {
          CanonicalDatabase.configure(db, databaseKey);
        } finally {
          db.close();
        }
        final history = CanonicalGroupKeyStore(
          '${peerRoot.path}/keys.sqlite',
          databaseKey,
        );
        await history.prepare();
        await history.checkpoint('complete');
        histories[peer] = history;
        if (peer == 'android') {
          for (var version = 1; version <= 12; version++) {
            await history.write(pair('g', version, key(version)), null);
          }
        } else {
          await history.write(pair('g', 4, key(4)), null);
        }
        final peerKeys = GroupKeyService(_CanonicalPeerKeys(history));
        await peerKeys.loadCurrentKey('g');
        peers[peer] = peerKeys;
      }
      GroupMessageCryptoService crypto(GroupKeyService keys) =>
          GroupMessageCryptoService(
            groupKeyService: keys,
            securePayloadPrefix: 'SEC:',
          );
      final oldUndelivered = (await crypto(
        peers['android']!,
      ).encryptGroupText(groupId: 'g', plainText: 'old pending'))!;
      expect(await crypto(owner).decryptGroupText(oldUndelivered), isNull);
      final runtime = _RepairRuntime();
      final flow = ChatGroupFlowService(
        facade: runtime,
        groupKeyService: owner,
        outboundCodec: ChatOutboundCodec(
          localPeerIdProvider: () => runtime.peerId,
        ),
        nextLocalMessageId: () => 'local',
      );
      final chat = Chat(
        peerId: 'g',
        name: 'Fixture',
        isGroup: true,
        ownerPeerId: runtime.peerId,
        memberPeerIds: ['owner', 'android', 'ios'],
      );
      await flow.recoverGroupKeyForMember(
        chat,
        requesterPeerId: 'android',
        reportedVersion: 12,
        resolveChat: () => chat,
      );
      expect(owner.keyVersionForGroup('g'), 13);
      final codec = ChatOutboundCodec(
        localPeerIdProvider: () => runtime.peerId,
      );
      for (final peer in peers.entries) {
        final payload = codec.decodeGroupKeyPayload(
          runtime.controls[peer.key]!,
        )!;
        await peer.value.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: payload['groupKey'] as String,
          keyVersion: payload['keyVersion'] as int,
        );
        expect((await histories[peer.key]!.readCurrent('g'))!.version, 13);
        final fromOwner = (await crypto(
          owner,
        ).encryptGroupText(groupId: 'g', plainText: 'new owner message'))!;
        expect(
          await crypto(peer.value).decryptGroupText(fromOwner),
          'new owner message',
        );
        final fromMember = (await crypto(
          peer.value,
        ).encryptGroupText(groupId: 'g', plainText: 'new member message'))!;
        expect(
          await crypto(owner).decryptGroupText(fromMember),
          'new member message',
        );
        final bytes = Uint8List.fromList([1, 2, 3, 4]);
        final encrypted = (await crypto(
          peer.value,
        ).encryptGroupBytes(groupId: 'g', plainBytes: bytes))!;
        expect(
          await crypto(
            owner,
          ).decryptGroupBytes(groupId: 'g', encryptedBytes: encrypted),
          bytes,
        );
        expect(await histories[peer.key]!.readVersion('g', 4), key(4));
      }
      expect(await histories['android']!.readVersion('g', 12), key(12));
      expect(await history().readVersion('g', 4), key(4));
      // Repair cannot invent an absent historical key. The canonical inbound
      // suite separately verifies no ledger/ACK after such a decrypt refusal.
      expect(await crypto(owner).decryptGroupText(oldUndelivered), isNull);
      await reopen();
      expect((await (await keys()).loadCurrentKeyPair('g'))!.version, 13);
    },
  );

  test(
    'stale foreground cannot roll back an independent current key',
    () async {
      final initial = await keys();
      await initial.applyIncomingGroupKey(
        groupId: 'g',
        groupKeyBase64: key(1),
        keyVersion: 1,
      );
      final foreground = await keys();
      final independent = await keys();
      await independent.applyIncomingGroupKey(
        groupId: 'g',
        groupKeyBase64: key(12),
        keyVersion: 12,
      );
      expect(foreground.keyVersionForGroup('g'), 1);

      // The historical 3.14.3 owner compared this delayed response against its
      // stale cache, then overwrote the independent writer's newer pair.
      expect(
        await foreground.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: key(2),
          keyVersion: 2,
        ),
        true,
      );
      expect(foreground.keyVersionForGroup('g'), 12);
      expect(await history().readCurrent('g'), (
        keyBase64: key(12),
        version: 12,
      ));
      expect(await history().readVersion('g', 2), key(2));

      // A second independent update makes this owner's cache stale again.
      await independent.applyIncomingGroupKey(
        groupId: 'g',
        groupKeyBase64: key(14),
        keyVersion: 14,
      );
      final rotation = await foreground.rotateGroupKey('g');
      expect(rotation.version, 15);
      expect(await history().readCurrent('g'), (
        keyBase64: rotation.keyBase64,
        version: 15,
      ));
      expect(await history().readVersion('g', 12), key(12));
      expect(await history().readVersion('g', 14), key(14));
    },
  );

  test(
    'retained recovery key outside candidate window does not repair legacy decrypt',
    () async {
      await history().write(pair('g', 1, key(1)), null);
      final service = await keys();
      final crypto = GroupMessageCryptoService(
        groupKeyService: service,
        securePayloadPrefix: 'SEC:',
      );
      final versioned = (await crypto.encryptGroupText(
        groupId: 'g',
        plainText: 'synthetic legacy message',
      ))!;
      final legacy = jsonDecode(versioned.substring(4)) as Map;
      legacy.remove('keyVersion');
      final ciphertext = 'SEC:${jsonEncode(legacy)}';
      for (var version = 2; version <= 12; version++) {
        await history().write(pair('g', version, key(version)), null);
      }
      expect(await service.decryptionCandidates('g'), hasLength(8));
      expect(await service.decryptionCandidates('g'), isNot(contains(key(1))));
      expect(await crypto.decryptGroupText(ciphertext), isNull);
      expect(
        await service.applyIncomingGroupKey(
          groupId: 'g',
          groupKeyBase64: key(1),
          keyVersion: 1,
        ),
        false,
      );
      expect(await crypto.decryptGroupText(ciphertext), isNull);
      expect(await service.loadKey('g', 1), key(1));
      expect(await history().readCurrent('g'), (
        keyBase64: key(12),
        version: 12,
      ));
    },
  );

  test(
    'independent workers race: same version conflicts, old read survives rotation',
    () async {
      final service = await keys();
      final first = await service.ensureGroupKey('g');
      final other = await keys();
      final results = await Future.wait([
        service.rotateGroupKey('g').then((_) => true, onError: (_) => false),
        other.rotateGroupKey('g').then((_) => true, onError: (_) => false),
      ]);
      expect(results.where((ok) => ok).length, 1);
      expect(await history().readVersion('g', 1), first);
      final h2 = history();
      await Future.wait([
        h2.write(pair('g', 3, key(3)), null),
        history().readVersion('g', 1).then((value) => expect(value, first)),
      ]);
      expect(
        (await history()
            .snapshot())['${CanonicalGroupKeyStore.versionPrefix}g'],
        3,
      );
      await expectLater(h2.write(pair('g', 3, key(4)), null), throwsStateError);
    },
  );

  test(
    'SQL failure rolls back key and pointer together; duplicate remains immutable',
    () async {
      await history().write(pair('g', 1, key(1)), null);
      final db = database();
      try {
        db.execute(
          "CREATE TRIGGER reject_group_pointer BEFORE UPDATE ON group_key_current BEGIN SELECT RAISE(ABORT,'injected full disk'); END",
        );
      } finally {
        db.close();
      }
      await expectLater(
        history().write(pair('g', 2, key(2)), null),
        throwsStateError,
      );
      expect(await history().readVersion('g', 2), isNull);
      expect(
        (await history()
            .snapshot())['${CanonicalGroupKeyStore.versionPrefix}g'],
        1,
      );
    },
  );

  test(
    'real SQLite FULL rolls back rotation and keeps current/history durable',
    () async {
      await history().write(pair('g', 1, key(1)), null);
      await expectLater(
        history().write(
          pair('g', 2, key(2)),
          null,
          beforeCommit: (db) {
            db.execute('CREATE TABLE disk_pressure(bytes BLOB)');
            final count =
                db.select('PRAGMA page_count').single.values.first as int;
            db.execute('PRAGMA max_page_count=$count');
            db.execute('INSERT INTO disk_pressure VALUES(randomblob(1048576))');
          },
        ),
        throwsStateError,
      );
      expect(await history().readVersion('g', 1), key(1));
      expect(await history().readVersion('g', 2), isNull);
      expect((await history().readCurrent('g'))!.version, 1);
    },
  );

  test('PLG3 uses exact durable history beyond legacy window', () async {
    final service = await keys();
    final writer = GroupMessageCryptoService(
      groupKeyService: service,
      securePayloadPrefix: 's:',
      writeVersionedBlobs: true,
    );
    final reader = GroupMessageCryptoService(
      groupKeyService: service,
      securePayloadPrefix: 's:',
    );
    await service.ensureGroupKey('g');
    final plain = Uint8List.fromList([1, 2, 3]);
    final blob = (await writer.encryptGroupBytes(
      groupId: 'g',
      plainBytes: plain,
    ))!;
    expect(ascii.decode(blob.sublist(0, 4)), 'PLG3');
    expect(ByteData.sublistView(blob).getUint64(8), 1);
    final legacy = (await reader.encryptGroupBytes(
      groupId: 'g',
      plainBytes: plain,
    ))!;
    expect(ascii.decode(legacy.sublist(0, 4)), 'PLG2');
    for (var i = 0; i < 9; i++) {
      await service.rotateGroupKey('g');
    }
    expect(
      await reader.decryptGroupBytes(groupId: 'g', encryptedBytes: blob),
      plain,
    );
    expect(
      await reader.decryptGroupBytes(groupId: 'other', encryptedBytes: blob),
      isNull,
    );
    final tampered = Uint8List.fromList(blob);
    ByteData.sublistView(tampered).setUint64(8, 2);
    expect(
      await reader.decryptGroupBytes(groupId: 'g', encryptedBytes: tampered),
      isNull,
    );
    await expectLater(
      reader.decodeGroupBlobBytes(groupId: 'g', encryptedBytes: tampered),
      throwsStateError,
    );
    final missing = Uint8List.fromList(blob);
    ByteData.sublistView(missing).setUint64(8, 100);
    expect(
      await reader.decryptGroupBytes(groupId: 'g', encryptedBytes: missing),
      isNull,
    );
    final truncated = Uint8List.fromList(blob.sublist(0, 10));
    await expectLater(
      reader.decodeGroupBlobBytes(groupId: 'g', encryptedBytes: truncated),
      throwsStateError,
    );
  });

  test(
    'legacy attempts are bounded; missing key never falls back to encrypted bytes',
    () async {
      final service = await keys();
      final crypto = GroupMessageCryptoService(
        groupKeyService: service,
        securePayloadPrefix: 's:',
      );
      await service.ensureGroupKey('g');
      final text = (await crypto.encryptGroupText(
        groupId: 'g',
        plainText: 'old',
      ))!;
      final blob = (await crypto.encryptGroupBytes(
        groupId: 'g',
        plainBytes: Uint8List.fromList([1, 2, 3]),
      ))!;
      for (var i = 0; i < 9; i++) {
        await service.rotateGroupKey('g');
      }
      expect((await history().readCandidates('g')).length, 8);
      expect(await service.loadKey('g', 1), isNotNull);
      expect(await crypto.decryptGroupText(text), 'old');
      final legacyText = jsonDecode(text.substring(2)) as Map;
      legacyText.remove('keyVersion');
      expect(
        await crypto.decryptGroupText('s:${jsonEncode(legacyText)}'),
        isNull,
      );
      expect(
        await crypto.decryptGroupBytes(groupId: 'g', encryptedBytes: blob),
        isNull,
      );
      await expectLater(
        crypto.decodeGroupBlobBytes(groupId: 'g', encryptedBytes: blob),
        throwsStateError,
      );
      await service.deleteGroupKeys('g');
      expect(await service.loadKey('g', 1), isNotNull);
    },
  );
}
