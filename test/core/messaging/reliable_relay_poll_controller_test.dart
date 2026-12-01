import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/reliable_codec.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/messaging/reliable_relay_poll_controller.dart';
import 'package:peerlink/core/relay/relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/signature_service.dart';

class _InMemoryIdentityKeyStore implements IdentityKeyStore {
  final Map<String, String> _values = <String, String>{};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }
}

class _FakeRelayClient implements RelayClient {
  _FakeRelayClient(this._fetchResults);

  final List<RelayFetchResult> _fetchResults;
  final List<String?> fetchCursors = <String?>[];
  final List<RelayAck> acked = <RelayAck>[];
  final List<List<String>> ackRelayServers = <List<String>>[];
  final List<RelayAckReceipt> ackReceipts = <RelayAckReceipt>[];
  final List<RelayGroupMembersUpdateEnvelope> groupMemberUpdates =
      <RelayGroupMembersUpdateEnvelope>[];
  int _fetchIndex = 0;

  @override
  Future<RelayFetchResult> fetch(
    String recipientId, {
    String? cursor,
    int limit = 100,
  }) async {
    fetchCursors.add(cursor);
    final index = _fetchIndex < _fetchResults.length
        ? _fetchIndex
        : _fetchResults.length - 1;
    _fetchIndex += 1;
    return _fetchResults[index];
  }

  @override
  Future<RelayAckReceipt> ack(
    RelayAck ack, {
    List<String> relayServers = const <String>[],
  }) async {
    acked.add(ack);
    ackRelayServers.add(relayServers);
    if (ackReceipts.isNotEmpty) {
      return ackReceipts.removeAt(0);
    }
    return const RelayAckReceipt(
      successfulServerUrls: <String>[],
      failedServerUrls: <String>[],
    );
  }

  @override
  void configureServers(List<String> servers) {}

  @override
  Future<RelayFetchResult> fetchFromServers(
    String recipientId, {
    required List<String> servers,
    String? cursor,
    int limit = 100,
  }) {
    return fetch(recipientId, cursor: cursor, limit: limit);
  }

  @override
  Future<void> registerPushToken({
    required String peerId,
    required String token,
  }) async {}

  @override
  Future<void> storeBlob(
    RelayBlobUploadEnvelope envelope, {
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async {}

  @override
  Future<RelayBlobStoreReceipt> storeBlobWithReceipt(
    RelayBlobUploadEnvelope envelope, {
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async =>
      RelayBlobStoreReceipt(blobId: envelope.id, relayServers: const []);

  @override
  Future<RelayWriteReceipt> store(
    RelayEnvelope envelope, {
    List<String> preferredServers = const <String>[],
  }) async {
    return RelayWriteReceipt.empty;
  }

  @override
  Future<RelayWriteReceipt> storeGroup(RelayGroupEnvelope envelope) async {
    return RelayWriteReceipt.empty;
  }

  @override
  Future<void> unregisterPushToken({
    required String peerId,
    required String token,
  }) async {}

  @override
  Future<RelayWriteReceipt> updateGroupMembers(
    RelayGroupMembersUpdateEnvelope envelope,
  ) async {
    groupMemberUpdates.add(envelope);
    return RelayWriteReceipt(
      objectId: envelope.groupId,
      attemptedRelayIds: const <String>['fake://relay'],
      successfulRelayIds: const <String>['fake://relay'],
      failedRelayReasons: const <String, String>{},
      requiredSuccessCount: 1,
      quorumSatisfied: true,
      completedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }

  @override
  Future<RelayBlobDownload> fetchBlob(
    String blobId, {
    List<String>? relayServers,
    void Function({
      required int receivedBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) async {
    throw UnimplementedError();
  }
}

Future<SessionManager> _buildSessionManager() async {
  final identity = IdentityService(keyStore: _InMemoryIdentityKeyStore());
  await identity.initialize();
  return SessionManager(
    identity: identity,
    crypto: SessionCrypto(),
    signatures: SignatureService(),
  );
}

Future<RelayEnvelope> _buildEnvelope({
  required SessionManager sender,
  required SessionManager recipient,
  Uint8List? payloadOverride,
}) async {
  final payload = payloadOverride ?? Uint8List.fromList('hello'.codeUnits);
  const envelopeId = 'env-1';
  final timestampMs = DateTime.now().millisecondsSinceEpoch;
  final signaturePayload = buildReliableSignaturePayload(
    envelopeId: envelopeId,
    from: sender.identity.nodeId,
    to: recipient.identity.nodeId,
    timestampMs: timestampMs,
    ttlSeconds: 60,
    payload: payload,
  );
  final signature = await sender.signatures.sign(
    signaturePayload,
    sender.identity.signingKeyPair,
  );
  return RelayEnvelope(
    id: envelopeId,
    from: sender.identity.nodeId,
    to: recipient.identity.nodeId,
    timestampMs: timestampMs,
    ttlSeconds: 60,
    payload: payload,
    signature: signature,
    senderSigningPublicKey: Uint8List.fromList(
      sender.identity.signingPublicKey.bytes,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('pause drains delivery without ACK or cursor advance', () async {
    final recipient = await _buildSessionManager();
    final sender = await _buildSessionManager();
    final envelope = await _buildEnvelope(sender: sender, recipient: recipient);
    final relay = _FakeRelayClient([
      RelayFetchResult(messages: [envelope], cursor: 'candidate'),
    ]);
    final entered = Completer<void>();
    final finish = Completer<void>();
    var calls = 0;
    String? cursor;
    final controller = ReliableRelayCatchUp(
      relay: relay,
      sessions: recipient,
      selfId: recipient.identity.nodeId,
      activePollInterval: const Duration(hours: 1),
      idlePollInterval: const Duration(hours: 1),
      isDisposed: () => false,
      isRelayEnabled: () => true,
      isInboundReady: () => true,
      buildSignaturePayload: buildReliableSignaturePayload,
      buildAckSignaturePayload: buildReliableAckSignaturePayload,
      handleReliableEnvelope:
          ({
            required envelopeId,
            required fromPeerId,
            groupId,
            required timestampMs,
            required bytes,
          }) async {
            if (++calls == 1) {
              entered.complete();
              await finish.future;
            }
            return true;
          },
      commitCursor: (value) async {
        cursor = value;
      },
      log: (_) {},
    );
    addTearDown(controller.stop);
    final first = controller.poll();
    await entered.future;
    controller.setForegroundAllowed(false);
    final wake = controller.pollForWake(
      deadline: DateTime.now().add(const Duration(seconds: 10)),
    );
    finish.complete();
    expect(await first, 0);
    expect(relay.acked, isEmpty);
    expect(cursor, isNull);
    expect(await controller.poll(), 0);
    expect(
      await controller.pollForWake(
        deadline: DateTime.now().subtract(const Duration(seconds: 1)),
      ),
      0,
    );
    expect(await wake, 1);
    expect(calls, 2);
    expect(relay.acked, hasLength(1));
    expect(cursor, 'candidate');
    controller.setForegroundAllowed(true);
  });

  test('missing durable handler cannot ACK; retry waits for commit', () async {
    final recipient = await _buildSessionManager();
    final sender = await _buildSessionManager();
    final envelope = await _buildEnvelope(
      sender: sender,
      recipient: recipient,
      payloadOverride: Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'id': 'synthetic-durable-envelope',
            'type': 'plainMessage',
            'ts': DateTime.now().millisecondsSinceEpoch,
            'payload': base64Encode(
              utf8.encode(jsonEncode({'text': 'synthetic'})),
            ),
          }),
        ),
      ),
    );
    final relay = _FakeRelayClient([
      RelayFetchResult(messages: [envelope], cursor: 'after-commit'),
    ]);
    final service = ReliableMessagingService(
      relay,
      recipient,
      recipient.identity.nodeId,
    );
    service.configureRelayServers(['https://relay.test']);
    addTearDown(service.dispose);
    var streamEvents = 0;
    final subscription = service.onMessage.listen((_) => streamEvents++);
    addTearDown(subscription.cancel);
    expect(await service.pollRelay(), 0);
    await Future<void>.delayed(Duration.zero);
    expect(streamEvents, 1);
    expect(relay.acked, isEmpty);
    final entered = Completer<void>();
    final committed = Completer<void>();
    service.setIncomingHandler((_) async {
      entered.complete();
      await committed.future;
      return true;
    });
    final replay = service.pollRelay();
    await entered.future;
    expect(relay.acked, isEmpty);
    expect(relay.fetchCursors, [null, null]);
    committed.complete();
    expect(await replay, 1);
    expect(relay.acked, hasLength(1));
  });

  test(
    'overlapping lifecycle poll awaits persistence and ACK of active batch',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final envelope = await _buildEnvelope(
        sender: sender,
        recipient: recipient,
      );
      final relay = _FakeRelayClient([
        RelayFetchResult(messages: [envelope], cursor: 'committed'),
      ]);
      final entered = Completer<void>();
      final durable = Completer<void>();
      String? committed;
      final controller = ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(hours: 1),
        idlePollInterval: const Duration(hours: 1),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required envelopeId,
              required fromPeerId,
              groupId,
              required timestampMs,
              required bytes,
            }) async {
              entered.complete();
              await durable.future;
              return true;
            },
        commitCursor: (cursor) async {
          committed = cursor;
        },
        log: (_) {},
      );
      final first = controller.poll();
      await entered.future;
      var overlapFinished = false;
      final overlapping = controller.poll().then((value) {
        overlapFinished = true;
        return value;
      });
      var idleFinished = false;
      final idle = controller.waitForIdle().then((_) {
        idleFinished = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(idleFinished, isFalse);
      expect(overlapFinished, isFalse);
      expect(relay.acked, isEmpty);
      expect(committed, isNull);
      durable.complete();
      expect(await Future.wait([first, overlapping]), [1, 1]);
      expect(relay.fetchCursors, hasLength(1));
      expect(relay.acked, hasLength(1));
      expect(committed, 'committed');
      await idle;
      expect(idleFinished, isTrue);
      controller.stop();
    },
  );

  test(
    'group signature validates fanout metadata and fails closed on tampering',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final source = await _buildEnvelope(sender: sender, recipient: recipient);
      final recipients = [recipient.identity.nodeId];
      final signature = await sender.signatures.sign(
        buildReliableGroupSignaturePayload(
          envelopeId: source.id,
          from: source.from,
          groupId: 'group:verified',
          recipients: recipients,
          timestampMs: source.timestampMs,
          ttlSeconds: source.ttlSeconds,
          payload: source.payload,
        ),
        sender.identity.signingKeyPair,
      );
      RelayEnvelope groupEnvelope({
        String group = 'group:verified',
        List<String>? members,
        Uint8List? bytes,
      }) => RelayEnvelope(
        id: source.id,
        from: source.from,
        to: source.to,
        groupId: group,
        recipients: members,
        timestampMs: source.timestampMs,
        ttlSeconds: source.ttlSeconds,
        payload: bytes ?? source.payload,
        signature: signature,
        senderSigningPublicKey: source.senderSigningPublicKey,
      );
      for (final candidate in [
        groupEnvelope(members: recipients),
        groupEnvelope(group: 'group:tampered', members: recipients),
        groupEnvelope(members: ['another-recipient']),
        groupEnvelope(),
        groupEnvelope(members: recipients, bytes: Uint8List.fromList([0])),
      ]) {
        final relay = _FakeRelayClient([
          RelayFetchResult(messages: [candidate], cursor: 'next'),
        ]);
        var handled = 0;
        String? committed;
        final controller = ReliableRelayCatchUp(
          relay: relay,
          sessions: recipient,
          selfId: recipient.identity.nodeId,
          activePollInterval: const Duration(hours: 1),
          idlePollInterval: const Duration(hours: 1),
          isDisposed: () => false,
          isRelayEnabled: () => true,
          isInboundReady: () => true,
          buildSignaturePayload: buildReliableSignaturePayload,
          buildAckSignaturePayload: buildReliableAckSignaturePayload,
          handleReliableEnvelope:
              ({
                required envelopeId,
                required fromPeerId,
                groupId,
                required timestampMs,
                required bytes,
              }) async {
                handled++;
                return true;
              },
          commitCursor: (cursor) async {
            committed = cursor;
          },
          log: (_) {},
        );
        final valid =
            candidate.groupId == 'group:verified' &&
            candidate.recipients == recipients &&
            candidate.payload == source.payload;
        expect(await controller.poll(), valid ? 1 : 0);
        expect(handled, valid ? 1 : 0);
        expect(relay.acked.length, valid ? 1 : 0);
        expect(committed, valid ? 'next' : null);
        controller.stop();
      }
    },
  );

  test(
    'publishes the same admin delegations that are sent to administrators',
    () async {
      final sessions = await _buildSessionManager();
      final relay = _FakeRelayClient(<RelayFetchResult>[
        RelayFetchResult(messages: <RelayEnvelope>[], cursor: null),
      ]);
      final service = ReliableMessagingService(
        relay,
        sessions,
        sessions.identity.nodeId,
      );
      service.configureRelayServers(const <String>['https://relay.test']);
      final owner = sessions.identity.nodeId;
      final issued = await service.issueGroupAdminDelegations(
        groupId: 'group:1',
        ownerPeerId: owner,
        adminPeerIds: const <String>['admin-peer'],
        delegationVersion: 2,
      );

      await service.updateGroupMembers(
        groupId: 'group:1',
        ownerPeerId: owner,
        memberPeerIds: <String>[owner, 'admin-peer'],
        delegationVersion: 2,
        adminPeerIds: const <String>['admin-peer'],
        requireConfirmation: true,
      );

      expect(relay.groupMemberUpdates.single.adminDelegations, issued);
      final recovered = await service.issueGroupAdminDelegations(
        groupId: 'group:1',
        ownerPeerId: owner,
        adminPeerIds: ['admin-peer'],
        delegationVersion: 2,
      );
      expect(recovered, issued);
      await service.dispose();
    },
  );

  test(
    'second administrator rotation republishes a usable token for first administrator',
    () async {
      final sessions = await _buildSessionManager();
      final relay = _FakeRelayClient(<RelayFetchResult>[
        RelayFetchResult(messages: <RelayEnvelope>[], cursor: null),
      ]);
      final service = ReliableMessagingService(
        relay,
        sessions,
        sessions.identity.nodeId,
      );
      service.configureRelayServers(const <String>['https://relay.test']);
      final owner = sessions.identity.nodeId;
      await service.issueGroupAdminDelegations(
        groupId: 'group:1',
        ownerPeerId: owner,
        adminPeerIds: const <String>['admin-one'],
        delegationVersion: 2,
      );
      await service.updateGroupMembers(
        groupId: 'group:1',
        ownerPeerId: owner,
        memberPeerIds: <String>[owner, 'admin-one', 'member'],
        delegationVersion: 2,
        adminPeerIds: const <String>['admin-one'],
        requireConfirmation: true,
      );
      final rotated = await service.issueGroupAdminDelegations(
        groupId: 'group:1',
        ownerPeerId: owner,
        adminPeerIds: const <String>['admin-one', 'admin-two'],
        delegationVersion: 3,
      );

      await service.updateGroupMembers(
        groupId: 'group:1',
        ownerPeerId: owner,
        memberPeerIds: <String>[owner, 'admin-one', 'admin-two', 'member'],
        delegationVersion: 3,
        adminPeerIds: const <String>['admin-one', 'admin-two'],
        requireConfirmation: true,
      );

      final published = relay.groupMemberUpdates.last.adminDelegations;
      expect(published, rotated);
      expect(
        published.singleWhere((token) => token['adminPeerId'] == 'admin-one'),
        rotated.singleWhere((token) => token['adminPeerId'] == 'admin-one'),
      );
      await service.dispose();
    },
  );

  test(
    'poll retains committed cursor until durable delivery and ACK succeed',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final envelope = await _buildEnvelope(
        sender: sender,
        recipient: recipient,
      );
      final relay = _FakeRelayClient(<RelayFetchResult>[
        RelayFetchResult(
          messages: <RelayEnvelope>[envelope],
          cursor: 'cursor-1',
        ),
        RelayFetchResult(
          messages: <RelayEnvelope>[envelope],
          cursor: 'cursor-1',
        ),
      ]);

      var deliveryAttempts = 0;
      final controller = ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(seconds: 1),
        idlePollInterval: const Duration(seconds: 2),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required String envelopeId,
              required String fromPeerId,
              String? groupId,
              required int timestampMs,
              required Uint8List bytes,
            }) async {
              deliveryAttempts += 1;
              return deliveryAttempts > 1;
            },
        log: (_) {},
      );

      await controller.poll();
      await controller.poll();

      expect(relay.fetchCursors, <String?>[null, null]);
      expect(deliveryAttempts, 2);
      expect(relay.acked, hasLength(1));
      expect(relay.acked.single.id, envelope.id);
    },
  );

  test(
    'undecryptable batches back off periodic polling but explicit recovery is immediate',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final envelope = await _buildEnvelope(
        sender: sender,
        recipient: recipient,
      );
      final relay = _FakeRelayClient([
        RelayFetchResult(messages: [envelope], cursor: 'uncommitted'),
      ]);
      var canDeliver = false;
      final controller = ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(milliseconds: 20),
        idlePollInterval: const Duration(seconds: 10),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required String envelopeId,
              required String fromPeerId,
              String? groupId,
              required int timestampMs,
              required Uint8List bytes,
            }) async => canDeliver,
        log: (_) {},
      );
      addTearDown(controller.stop);
      for (var i = 0; i < 5; i++) {
        expect(await controller.poll(), 0);
      }
      final attempts = relay.fetchCursors.length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(relay.fetchCursors.length, attempts);
      expect(relay.acked, isEmpty);
      expect(relay.fetchCursors.every((cursor) => cursor == null), isTrue);
      canDeliver = true;
      expect(await controller.poll(), 1);
      expect(relay.acked, hasLength(1));
    },
  );

  test(
    'poll commits candidate cursor after durable delivery and ACK',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final envelope = await _buildEnvelope(
        sender: sender,
        recipient: recipient,
      );
      final relay = _FakeRelayClient(<RelayFetchResult>[
        RelayFetchResult(
          messages: <RelayEnvelope>[envelope],
          cursor: 'cursor-1',
        ),
        RelayFetchResult(messages: const <RelayEnvelope>[], cursor: 'cursor-2'),
      ]);
      final controller = ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(seconds: 1),
        idlePollInterval: const Duration(seconds: 2),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required String envelopeId,
              required String fromPeerId,
              String? groupId,
              required int timestampMs,
              required Uint8List bytes,
            }) async => true,
        log: (_) {},
      );

      await controller.poll();
      await controller.poll();

      expect(relay.fetchCursors, <String?>[null, 'cursor-1']);
      expect(relay.acked, hasLength(1));
    },
  );

  test('restores only a durably committed cursor after a restart', () async {
    final recipient = await _buildSessionManager();
    final sender = await _buildSessionManager();
    final envelope = await _buildEnvelope(sender: sender, recipient: recipient);
    String? persistedCursor;
    final firstRelay = _FakeRelayClient(<RelayFetchResult>[
      RelayFetchResult(messages: <RelayEnvelope>[envelope], cursor: 'cursor-1'),
    ]);
    Future<ReliableRelayCatchUp> create(_FakeRelayClient relay) async {
      return ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(seconds: 1),
        idlePollInterval: const Duration(seconds: 2),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required String envelopeId,
              required String fromPeerId,
              String? groupId,
              required int timestampMs,
              required Uint8List bytes,
            }) async => true,
        log: (_) {},
        loadCommittedCursor: () async => persistedCursor,
        commitCursor: (cursor) async => persistedCursor = cursor,
      );
    }

    await (await create(firstRelay)).poll();
    final restartedRelay = _FakeRelayClient(<RelayFetchResult>[
      RelayFetchResult(messages: const <RelayEnvelope>[], cursor: 'cursor-2'),
    ]);
    await (await create(restartedRelay)).poll();

    expect(persistedCursor, 'cursor-2');
    expect(restartedRelay.fetchCursors, <String?>['cursor-1']);
  });

  test(
    'partial targeted ACK does not defer delivery and retries failed replicas',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final envelope = await _buildEnvelope(
        sender: sender,
        recipient: recipient,
      );
      final relay = _FakeRelayClient(<RelayFetchResult>[
        RelayFetchResult(
          fetchedMessages: <RelayFetchedEnvelope>[
            RelayFetchedEnvelope(
              envelope: envelope,
              relayServers: const <String>[
                'http://relay1.example',
                'http://relay2.example',
                'http://relay3.example',
              ],
            ),
          ],
          cursor: 'cursor-1',
        ),
        RelayFetchResult(messages: const <RelayEnvelope>[], cursor: 'cursor-2'),
      ]);
      relay.ackReceipts.addAll(const <RelayAckReceipt>[
        RelayAckReceipt(
          successfulServerUrls: <String>[
            'http://relay1.example',
            'http://relay3.example',
          ],
          failedServerUrls: <String>['http://relay2.example'],
        ),
        RelayAckReceipt(
          successfulServerUrls: <String>['http://relay2.example'],
          failedServerUrls: <String>[],
        ),
      ]);
      final controller = ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(seconds: 1),
        idlePollInterval: const Duration(seconds: 2),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required String envelopeId,
              required String fromPeerId,
              String? groupId,
              required int timestampMs,
              required Uint8List bytes,
            }) async => true,
        log: (_) {},
      );

      await controller.poll();
      await controller.poll();

      expect(relay.fetchCursors, <String?>[null, 'cursor-1']);
      expect(relay.acked, hasLength(2));
      expect(relay.ackRelayServers, <List<String>>[
        <String>[
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        <String>['http://relay2.example'],
      ]);
    },
  );

  test(
    'empty poll must not advance cursor while deferred replay is pending',
    () async {
      final recipient = await _buildSessionManager();
      final sender = await _buildSessionManager();
      final envelope = await _buildEnvelope(
        sender: sender,
        recipient: recipient,
      );
      final relay = _FakeRelayClient(<RelayFetchResult>[
        RelayFetchResult(
          messages: <RelayEnvelope>[envelope],
          cursor: 'cursor-1',
        ),
        RelayFetchResult(messages: const <RelayEnvelope>[], cursor: 'cursor-1'),
        RelayFetchResult(
          messages: <RelayEnvelope>[envelope],
          cursor: 'cursor-1',
        ),
      ]);

      var deliveryAttempts = 0;
      final controller = ReliableRelayCatchUp(
        relay: relay,
        sessions: recipient,
        selfId: recipient.identity.nodeId,
        activePollInterval: const Duration(seconds: 1),
        idlePollInterval: const Duration(seconds: 2),
        isDisposed: () => false,
        isRelayEnabled: () => true,
        isInboundReady: () => true,
        buildSignaturePayload: buildReliableSignaturePayload,
        buildAckSignaturePayload: buildReliableAckSignaturePayload,
        handleReliableEnvelope:
            ({
              required String envelopeId,
              required String fromPeerId,
              String? groupId,
              required int timestampMs,
              required Uint8List bytes,
            }) async {
              deliveryAttempts += 1;
              return deliveryAttempts >= 2;
            },
        log: (_) {},
      );

      await controller.poll();
      await controller.poll();
      await controller.poll();

      expect(relay.fetchCursors, <String?>[null, null, null]);
      expect(deliveryAttempts, 2);
      expect(relay.acked, hasLength(1));
      expect(relay.acked.single.id, envelope.id);
    },
  );

  test('poll skips fetch until inbound consumer is ready', () async {
    final recipient = await _buildSessionManager();
    final relay = _FakeRelayClient(<RelayFetchResult>[
      RelayFetchResult(messages: const <RelayEnvelope>[], cursor: null),
    ]);

    final controller = ReliableRelayCatchUp(
      relay: relay,
      sessions: recipient,
      selfId: recipient.identity.nodeId,
      activePollInterval: const Duration(seconds: 1),
      idlePollInterval: const Duration(seconds: 2),
      isDisposed: () => false,
      isRelayEnabled: () => true,
      isInboundReady: () => false,
      buildSignaturePayload: buildReliableSignaturePayload,
      buildAckSignaturePayload: buildReliableAckSignaturePayload,
      handleReliableEnvelope:
          ({
            required String envelopeId,
            required String fromPeerId,
            String? groupId,
            required int timestampMs,
            required Uint8List bytes,
          }) async {
            fail(
              'handleReliableEnvelope should not be called when inbound is not ready',
            );
          },
      log: (_) {},
    );

    await controller.poll();

    expect(relay.fetchCursors, isEmpty);
    expect(relay.acked, isEmpty);
  });
}
