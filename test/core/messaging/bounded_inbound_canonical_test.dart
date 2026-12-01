// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/bounded_blob_download.dart';
import 'package:peerlink/app/composition/chat_inbound_application_composition.dart';
import 'package:peerlink/app/composition/ios_nse_relay_catchup_composition.dart';
import 'package:peerlink/app/composition/shared_storage_composition.dart';
import 'package:peerlink/features/notifications/application/notification_message_hint.dart';
import 'package:peerlink/core/messaging/bounded_inbound_pipeline.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/messaging/reliable_codec.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/bounded_relay_port.dart';
import 'package:peerlink/core/relay/relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/sqlite_reliable_delivery_ledger.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:peerlink/core/security/group_key_service.dart';
import 'package:peerlink/core/security/group_message_crypto_service.dart';
import 'package:peerlink/features/chat/application/chat_inbound_ports.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart'
    hide ChatMessage;
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:peerlink/features/profile/application/profile_inbound_handler.dart';
import 'package:sqlite3/sqlite3.dart';

class _Secrets implements SecretStore, IdentityKeyStore {
  _Secrets({this.backing});
  final File? backing;
  bool failGroupWrites = false;
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (failGroupWrites && key == 'peerlink.group_keys') {
      throw StateError('synthetic protected-state write failure');
    }
    values[key] = value;
    await _flush();
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
    await _flush();
  }

  Future<void> _flush() async {
    final target = backing;
    if (target == null) return;
    // Host-only synthetic secrets, never wired to production or a user root.
    final stage = File('${target.path}.tmp');
    await stage.writeAsString(jsonEncode(values), flush: true);
    await stage.rename(target.path);
  }
}

class _Account extends Fake implements InboundAccountPort {}

class _Profile extends Fake implements ProfileInboundHandler {}

class _Runtime extends Fake implements GroupFlowRuntimePort {
  _Runtime(this.peerId);
  @override
  final String peerId;
  int blobs = 0;
  @override
  Future<void> sendControlMessage(
    String peerId, {
    required String kind,
    required String text,
  }) async {}
  @override
  Future<RelayBlobDownload> downloadBlob(
    String blobId, {
    List<String>? relayServers,
  }) async {
    blobs++;
    throw StateError('unbounded blob must never be invoked');
  }
}

class _Relay extends Fake implements RelayClient, BoundedRelayPort {
  final envelopes = <RelayEnvelope>[];
  final acked = <String>[];
  bool failAck = false;
  Future<void> Function()? beforeAck;
  @override
  void configureServers(List<String> servers) {}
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
  Future<RelayFetchResult> fetch(
    String recipientId, {
    String? cursor,
    int limit = 100,
  }) async => RelayFetchResult(
    messages: List.of(envelopes),
    cursor: 'candidate',
    hadSuccessfulServer: true,
  );
  @override
  Future<RelayFetchResult> fetchBounded(
    String recipientId,
    InboundExecution execution, {
    String? cursor,
    List<String>? relayServers,
    String? priorityEnvelopeId,
  }) => fetch(recipientId);
  @override
  Future<RelayAckReceipt> ack(
    RelayAck ack, {
    List<String> relayServers = const [],
  }) async {
    await beforeAck?.call();
    if (failAck) throw StateError('network unavailable');
    acked.add(ack.id);
    return const RelayAckReceipt(
      successfulServerUrls: ['https://relay.test'],
      failedServerUrls: [],
    );
  }

  @override
  Future<RelayAckReceipt> ackBounded(
    RelayAck ack,
    InboundExecution execution, {
    required List<String> relayServers,
  }) async {
    execution.check(network: true);
    return this.ack(ack, relayServers: relayServers);
  }
}

class _MemoryHttpRelay extends HttpRelayClient {
  _MemoryHttpRelay(this.source) : super(servers: const []);
  final _Relay source;
  @override
  Future<RelayFetchResult> fetchBounded(
    String recipientId,
    InboundExecution execution, {
    String? cursor,
    List<String>? relayServers,
    String? priorityEnvelopeId,
  }) => source.fetchBounded(
    recipientId,
    execution,
    cursor: cursor,
    relayServers: relayServers,
    priorityEnvelopeId: priorityEnvelopeId,
  );
  @override
  Future<RelayAckReceipt> ackBounded(
    RelayAck ack,
    InboundExecution execution, {
    required List<String> relayServers,
  }) => source.ackBounded(ack, execution, relayServers: relayServers);
}

class _Summaries extends ChatDatabaseSummaryStore {
  bool fail = false;
  bool rejectLoadAll = false;
  @override
  Future<List<Map<String, dynamic>>> loadAll() => rejectLoadAll
      ? throw StateError('Bounded delivery must not enumerate summaries')
      : super.loadAll();
  @override
  Future<void> save(String peerId, Map<String, dynamic> json) async {
    if (fail) throw StateError('injected storage failure');
    await super.save(peerId, json);
  }
}

class _Sessions extends SessionManager {
  _Sessions(IdentityService identity)
    : super(
        identity: identity,
        crypto: SessionCrypto(),
        signatures: SignatureService(),
      );
  Future<void> Function()? beforeDecrypt;
  @override
  Future<Uint8List> decrypt(String peerId, Uint8List payload) async {
    await beforeDecrypt?.call();
    return super.decrypt(peerId, payload);
  }
}

class _Ledger extends SqliteReliableDeliveryLedger {
  bool locked = false;
  bool failCommit = false;
  Future<void> Function()? afterCommit;
  @override
  Future<bool> contains(String id) async {
    if (locked) throw const InboundStopped(InboundRunStatus.storageUnavailable);
    return super.contains(id);
  }

  @override
  Future<bool> markDeliveredIfAbsent(String id) async {
    if (failCommit) throw StateError('injected ledger failure');
    final first = await super.markDeliveredIfAbsent(id);
    await afterCommit?.call();
    return first;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Secrets secrets;
  late StorageService storage;
  late IdentityService sender;
  late IdentityService recipient;
  late SessionManager senderSessions;
  late _Sessions recipientSessions;
  late _Ledger ledger;
  late ReliableMessagingService messaging;
  late _Relay relay;
  late _Runtime runtime;
  late _Summaries summaries;
  late List<ChatInboundApplicationDependencies> applications;
  late List<InboundNotification> notifications;
  late BoundedInboundPipeline pipeline;
  Future<void> Function(InboundExecution)? beforePersist;
  Future<void> Function(InboundExecution)? afterPersist;
  BoundedBlobDownloadPort? mediaPort;

  InboundExecution execution({
    InboundCancellation? cancellation,
    bool media = false,
    DiagnosticContext? diagnostic,
  }) => InboundExecution(
    diagnostic: diagnostic,
    deadline: DateTime.now().add(const Duration(seconds: 10)),
    cancellation: cancellation ?? InboundCancellation(),
    limits: media
        ? const InboundLimits(
            maxBytes: 2 * 1024 * 1024,
            maxBlobBytes: 1024 * 1024,
          )
        : const InboundLimits(),
  );
  Future<List<Map<String, dynamic>>> rows() =>
      ChatDatabaseService.instance.getMessagesAsJson(sender.nodeId);
  ReliableMessagingService service() {
    final owner = ReliableMessagingService(
      relay,
      recipientSessions,
      recipient.nodeId,
      stateBox: storage.getSettings(),
      deliveryLedger: ledger,
    );
    owner.configureRelayServers([
      'https://relay.test',
    ], startBackgroundWork: false);
    return owner;
  }

  BoundedInboundPipeline bind(ReliableMessagingService owner) =>
      owner.createBoundedInbound(
        drainMedia: (execution) async {
          if (applications.isNotEmpty) {
            await applications.last.drainMedia(execution);
          }
        },
        persist: (envelope, context) async {
          await beforePersist?.call(context);
          context.check();
          final app = ChatInboundApplicationComposition.create(
            boundedBlobDownload: mediaPort,
            decryptDirectBytes: owner.decryptFromPeerBounded,
            storage: storage,
            runtime: runtime,
            account: _Account(),
            profile: _Profile(),
            execution: context,
            summaryStore: summaries,
          );
          applications.add(app);
          await app.service.handle(ChatMessage.fromReliableEnvelope(envelope));
          await afterPersist?.call(context);
          return app.notificationProjection();
        },
        notify: (projection) async => notifications.add(projection),
      );

  Future<void> seed({
    String id = 'message',
    String text = 'private text',
    bool encrypted = true,
    String kind = 'text',
    int? timestampMs,
  }) async {
    final timestamp = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    var payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'id': id,
          'text': text,
          'kind': kind,
          'sentAtMs': timestamp,
        }),
      ),
    );
    if (encrypted) {
      payload = await senderSessions.encrypt(recipient.nodeId, payload);
    }
    final bytes = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'id': id,
          'type': encrypted ? 'secureMessage' : 'plainMessage',
          'ts': timestamp,
          'payload': base64Encode(payload),
          'senderIdentityBundleV3': sender.identityBundleV3Json,
        }),
      ),
    );
    final signature = await senderSessions.signatures.sign(
      buildReliableSignaturePayload(
        envelopeId: id,
        from: sender.nodeId,
        to: recipient.nodeId,
        timestampMs: timestamp,
        ttlSeconds: 86400,
        payload: bytes,
      ),
      sender.signingKeyPair,
    );
    relay.envelopes
      ..clear()
      ..add(
        RelayEnvelope(
          id: id,
          from: sender.nodeId,
          to: recipient.nodeId,
          timestampMs: timestamp,
          ttlSeconds: 86400,
          payload: bytes,
          signature: signature,
          senderSigningPublicKey: Uint8List.fromList(
            sender.signingPublicKey.bytes,
          ),
        ),
      );
  }

  setUp(() async {
    final workerRoot = Platform.environment['NSE_STATE_ROOT'];
    root = workerRoot == null
        ? await Directory.systemTemp.createTemp('bounded-canonical-')
        : Directory(workerRoot);
    final secretFile = workerRoot == null
        ? null
        : File('${root.path}/synthetic-secrets.json');
    secrets = _Secrets(backing: secretFile);
    if (secretFile != null && await secretFile.exists()) {
      secrets.values.addAll(
        Map<String, String>.from(
          jsonDecode(await secretFile.readAsString()) as Map,
        ),
      );
    }
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async =>
          workerRoot == null ? root : Directory('${root.path}/profile'),
    );
    if (Platform.environment['NSE_STATE_ACTION'] == 'receive') {
      await storage.initLightweight();
    } else {
      await storage.init(); // Real canonical SQLCipher, synthetic profile only.
    }
    await storage.getSettings().put(
      PeerAccessControlService.allowMessagesOnlyFromContactsKey,
      false,
    );
    sender = IdentityService(keyStore: _Secrets());
    recipient = IdentityService(keyStore: secrets);
    await sender.initialize();
    await recipient.initialize();
    senderSessions = SessionManager(
      identity: sender,
      crypto: SessionCrypto(),
      signatures: SignatureService(),
    );
    recipientSessions = _Sessions(recipient);
    await senderSessions.trustPeerIdentity(
      peerId: recipient.nodeId,
      signingPublicKey: recipient.signingPublicKey,
      agreementPublicKey: recipient.agreementPublicKey,
    );
    await senderSessions.establishOfflineSession(recipient.nodeId);
    relay = _Relay();
    runtime = _Runtime(recipient.nodeId);
    summaries = _Summaries();
    applications = [];
    notifications = [];
    beforePersist = null;
    afterPersist = null;
    mediaPort = null;
    ledger = _Ledger();
    messaging = service();
    pipeline = bind(messaging);
  });
  tearDown(() async {
    await messaging.dispose();
    for (final app in applications) {
      app.dispose();
    }
    await storage.dispose();
    await StorageService.resetForTesting();
    if (Platform.environment['NSE_STATE_ROOT'] == null) {
      await root.delete(recursive: true);
    }
  });

  test(
    'real encrypted decrypt, canonical message/summary/ledger commit precede ACK',
    () async {
      await seed();
      relay.beforeAck = () async {
        expect((await rows()).single['text'], 'private text');
        expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
        expect(await SqliteReliableDeliveryLedger().contains('message'), true);
        final db = sqlite3.open(
          '${root.path}/${CanonicalDatabase.relativePath}',
        );
        try {
          CanonicalDatabase.configure(
            db,
            secrets.values[CanonicalDatabase.keyName]!,
          );
          expect(
            db.select('SELECT COUNT(*) AS n FROM chat_messages').single['n'],
            1,
          );
        } finally {
          db.close();
        }
      };
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(relay.acked, ['message']);
      expect(notifications.single.displayLabel, 'PeerLink');
      expect(
        latin1.decode(
          File(
            '${root.path}/${CanonicalDatabase.relativePath}',
          ).readAsBytesSync(),
        ),
        isNot(contains('private text')),
      );
    },
  );

  for (final kind in MessagingTargetKind.values) {
    test(
      'structured ${kind.name} send defers after real pending commit without relay',
      () async {
        final lines = <String>[];
        final logger = DiagnosticLogger(
          console: (_) {},
          file: lines.add,
          enabled: (_) => true,
        );
        messaging.configureRelayServers([], startBackgroundWork: false);
        final context = logger.context();
        final receipt = await context.run(
          () => messaging.sendPayload(
            'PRIVATE_TARGET',
            {'text': 'PRIVATE_MESSAGE'},
            targetKind: kind,
            recipients: ['PRIVATE_RECIPIENT'],
            messageId: 'PRIVATE_MESSAGE_ID',
          ),
        );
        expect(receipt.sent, isFalse);
        final records = lines
            .where((line) => line.startsWith('{'))
            .map((line) => jsonDecode(line) as Map)
            .toList();
        expect(
          records.any(
            (record) =>
                record['event_code'] == 'PENDING_COMMIT' &&
                record['result'] == 'success',
          ),
          isTrue,
        );
        expect(
          records.any((record) => record['reason_code'] == 'relay_unavailable'),
          isTrue,
        );
        expect(records.last['event_code'], 'CHAT_SEND');
        expect(records.last['result'], 'deferred');
        expect(
          records.every(
            (record) => record['operation_id'] == context.operationId,
          ),
          isTrue,
        );
        expect(lines.join(), isNot(contains('PRIVATE')));
      },
    );
  }
  test('no ACK while canonical persistence is pending', () async {
    await seed();
    final entered = Completer<void>();
    final release = Completer<void>();
    beforePersist = (_) async {
      entered.complete();
      await release.future;
    };
    final run = pipeline.run(execution());
    await entered.future;
    expect(relay.acked, isEmpty);
    expect(await rows(), isEmpty);
    release.complete();
    expect((await run).status, InboundRunStatus.completed);
  });

  test(
    'exact target read distinguishes missing ledger and message without new delivery effects',
    () async {
      await seed();
      final lines = <String>[];
      final logger = DiagnosticLogger(
        console: lines.add,
        file: lines.add,
        enabled: (_) => true,
      );
      final context = execution(diagnostic: logger.context());
      expect((await pipeline.run(context)).status, InboundRunStatus.completed);
      final state = applications.last.state;
      final ackCount = relay.acked.length;
      expect(
        await state.readCommittedNotificationTarget(
          peerId: sender.nodeId,
          messageId: 'missing',
          group: false,
        ),
        isNull,
      );
      expect(
        await state.readCommittedNotificationTarget(
          peerId: 'other',
          messageId: 'message',
          group: false,
        ),
        isNull,
      );
      expect(
        await state.readCommittedNotificationTarget(
          peerId: sender.nodeId,
          messageId: 'message',
          group: false,
        ),
        isNotNull,
      );
      final failures = lines
          .map(jsonDecode)
          .whereType<Map>()
          .where(
            (r) =>
                r['event_code'] == 'NOTIFICATION_PRESENTATION' &&
                r['result'] == 'deferred',
          )
          .toList();
      expect(
        failures.map((r) => r['checkpoint']),
        containsAll([
          'notification_target_ledger',
          'notification_target_scope',
        ]),
      );
      expect(
        failures.every(
          (r) =>
              r['operation_id'] == context.diagnostic.operationId &&
              r['run_id'] == context.diagnostic.runId &&
              (r['reason_code'] == 'not_found' ||
                  r['reason_code'] == 'inbound_scope_mismatch'),
        ),
        true,
      );
      expect(lines.join(), isNot(contains(sender.nodeId)));
      expect(lines.join(), isNot(contains('private text')));
      expect(relay.acked.length, ackCount);
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
    },
  );
  test(
    'storage failure leaves no ledger or ACK; foreground retry repairs partial commit',
    () async {
      await seed();
      summaries.fail = true;
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.storageUnavailable,
      );
      expect(relay.acked, isEmpty);
      expect(await SqliteReliableDeliveryLedger().contains('message'), false);
      summaries.fail = false;
      final foreground = ChatInboundApplicationComposition.create(
        storage: storage,
        runtime: runtime,
        account: _Account(),
        profile: _Profile(),
        summaryStore: summaries,
        showMessageNotification:
            ({
              required fromPeerId,
              required message,
              required badgeCount,
              chatId,
              messageId,
              senderPeerId,
              groupTitle,
            }) async {},
      );
      applications.add(foreground);
      messaging.setIncomingHandler((envelope) async {
        await foreground.service.handle(
          ChatMessage.fromReliableEnvelope(envelope),
        );
        return true;
      });
      expect(await messaging.pollRelay(), 1);
      expect(await rows(), hasLength(1));
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
    },
  );
  test('cancel before commit forbids ACK and persistence', () async {
    await seed();
    beforePersist = (context) async => context.cancellation.cancel();
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.cancelled,
    );
    await pipeline.waitForIdle();
    expect(await rows(), isEmpty);
    expect(relay.acked, isEmpty);
  });
  test(
    'commit then interruption then reopened DB/owner replay stays idempotent',
    () async {
      await seed();
      afterPersist = (context) async => context.cancellation.cancel();
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.cancelled,
      );
      await pipeline.waitForIdle();
      expect(await rows(), hasLength(1));
      expect(relay.acked, isEmpty);
      await messaging.dispose();
      await storage.dispose();
      storage = StorageService(
        secretStore: secrets,
        rootDirectoryResolver: () async => root,
      );
      await storage.init();
      afterPersist = null;
      messaging = service();
      pipeline = bind(messaging);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(await rows(), hasLength(1));
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
      expect(relay.acked, ['message']);
    },
  );
  test(
    'lost ACK replay uses durable ledger and emits no second notification',
    () async {
      await seed();
      relay.failAck = true;
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.retryRequired,
      );
      expect(await SqliteReliableDeliveryLedger().contains('message'), true);
      relay.failAck = false;
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(
        notifications,
        isEmpty,
      ); // Conservative fallback after ACK interruption.
      expect(await rows(), hasLength(1));
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
    },
  );
  test(
    'duplicate envelope does not increment unread or project twice',
    () async {
      await seed();
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(await rows(), hasLength(1));
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
      expect(notifications, hasLength(1));
    },
  );
  test(
    'bounded direct crypto missing local session defers without network',
    () async {
      await expectLater(
        messaging.decryptFromPeerBounded(
          'unknown-peer',
          Uint8List(64),
          execution(),
        ),
        throwsA(
          isA<InboundStopped>().having(
            (error) => error.status,
            'status',
            InboundRunStatus.retryRequired,
          ),
        ),
      );
      expect(relay.envelopes, isEmpty);
      expect(relay.acked, isEmpty);
    },
  );

  test(
    'large media persists placeholder and retry metadata without blob download',
    () async {
      final codec = ChatOutboundCodec(localPeerIdProvider: () => sender.nodeId);
      // Use the canonical codec wire prefix/shape; no separate media protocol.
      final text =
          '${ChatOutboundCodec.directBlobRefPrefix}${jsonEncode({'messageId': 'media', 'peerId': sender.nodeId, 'blobId': 'blob', 'fileName': 'large.mp4', 'contentKind': 'media', 'fileSizeBytes': 100000000, 'mimeType': 'video/mp4'})}';
      expect(codec.decodeDirectBlobRefPayload(text), isNotNull);
      await seed(id: 'media', text: text);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      final message = (await rows()).single;
      expect(message['localFilePath'], isNull);
      expect(message['transferredBytes'], 0);
      expect(runtime.blobs, 0);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(await rows(), hasLength(1));
    },
  );

  test(
    'production composition: ACK precedes optional streaming media publication',
    () async {
      final plain = Uint8List.fromList(List.generate(8192, (i) => i % 251));
      final encrypted = await senderSessions.encrypt(recipient.nodeId, plain);
      final framed = Uint8List.fromList([
        ...ascii.encode('PLDM1'),
        ...encrypted,
      ]);
      var downloads = 0;
      mediaPort = HttpRelayClient(
        servers: ['https://relay.test'],
        httpClient: MockClient((request) async {
          expect(relay.acked, ['media']);
          expect((await rows()).single['localFilePath'], isNull);
          downloads++;
          return http.Response(
            jsonEncode({
              'id': 'blob',
              'sizeBytes': framed.length,
              'payload': base64Encode(framed),
              'fileName': 'image.jpg',
            }),
            200,
          );
        }),
      );
      await seed(
        id: 'media',
        text:
            '${ChatOutboundCodec.directBlobRefPrefix}${jsonEncode({'messageId': 'media', 'peerId': sender.nodeId, 'blobId': 'blob', 'fileName': 'image.jpg', 'contentKind': 'media', 'fileSizeBytes': plain.length, 'mimeType': 'image/jpeg'})}',
      );
      expect(
        (await pipeline.run(execution(media: true))).status,
        InboundRunStatus.completed,
      );
      expect(downloads, 1);
      final stored = (await rows()).single;
      final lease = await storage.acquireMedia(
        stored['localFilePath'] as String,
      );
      expect(await File(lease!.path).readAsBytes(), plain);
      await lease.release();
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
      expect(
        (await pipeline.run(execution(media: true))).status,
        InboundRunStatus.completed,
      );
      expect(downloads, 1);
    },
  );

  test(
    'cancellation during actual decrypt never reaches canonical commit',
    () async {
      await seed();
      final entered = Completer<void>();
      final release = Completer<void>();
      recipientSessions.beforeDecrypt = () async {
        entered.complete();
        await release.future;
      };
      final cancellation = InboundCancellation();
      final run = pipeline.run(execution(cancellation: cancellation));
      await entered.future;
      cancellation.cancel();
      expect((await run).status, InboundRunStatus.cancelled);
      release.complete();
      await pipeline.waitForIdle();
      expect(await rows(), isEmpty);
      expect(relay.acked, isEmpty);
    },
  );
  test(
    'deadline immediately before DB admission retains Relay envelope',
    () async {
      await seed();
      beforePersist = (context) async =>
          context.stop(InboundRunStatus.deadlineReached);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.deadlineReached,
      );
      expect(await rows(), isEmpty);
      expect(relay.acked, isEmpty);
    },
  );
  test('storage locked fails closed before decrypt persistence', () async {
    await seed();
    ledger.locked = true;
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.storageUnavailable,
    );
    expect(await rows(), isEmpty);
    expect(relay.acked, isEmpty);
  });
  test(
    'cancel after ledger commit then cold owner replay sends ACK without duplicate projection',
    () async {
      await seed();
      final cancellation = InboundCancellation();
      ledger.afterCommit = () async => cancellation.cancel();
      expect(
        (await pipeline.run(execution(cancellation: cancellation))).status,
        InboundRunStatus.cancelled,
      );
      await pipeline.waitForIdle();
      expect(await ledger.contains('message'), true);
      expect(relay.acked, isEmpty);
      ledger.afterCommit = null;
      await messaging.dispose();
      messaging = service();
      pipeline = bind(messaging);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(relay.acked, ['message']);
      expect(notifications, isEmpty);
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
    },
  );
  test(
    'two independent consumers share canonical unread and atomic projection claim',
    () async {
      await seed(encrypted: false);
      final bothEntered = Completer<void>();
      final release = Completer<void>();
      var entered = 0;
      beforePersist = (_) async {
        if (++entered == 2) bothEntered.complete();
        await release.future;
      };
      final second = service();
      try {
        final secondPipeline = bind(second);
        final firstRun = pipeline.run(execution());
        final secondRun = secondPipeline.run(execution());
        await bothEntered.future;
        release.complete();
        expect((await firstRun).status, InboundRunStatus.completed);
        expect((await secondRun).status, InboundRunStatus.completed);
        expect(await rows(), hasLength(1));
        expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
        expect(notifications, hasLength(1));
      } finally {
        await second.dispose();
      }
    },
  );
  test('bounded group text uses canonical group handling', () async {
    final group = Chat(
      peerId: 'group:bounded',
      name: 'Checked group',
      isGroup: true,
      ownerPeerId: sender.nodeId,
      memberPeerIds: [sender.nodeId, recipient.nodeId],
    );
    final seedApplication = ChatInboundApplicationComposition.create(
      storage: storage,
      runtime: runtime,
      account: _Account(),
      profile: _Profile(),
      summaryStore: summaries,
    );
    applications.add(seedApplication);
    await seedApplication.state.summaries.persistChatSummary(group);
    final codec = ChatOutboundCodec(localPeerIdProvider: () => sender.nodeId);
    await seed(
      text: codec.encodeGroupMessagePayload(
        groupChat: group,
        messageId: 'group-text',
        text: 'group text',
      ),
    );
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.completed,
    );
    expect(
      (await ChatDatabaseService.instance.getMessagesAsJson(
        group.peerId,
      )).single['text'],
      'group text',
    );
    expect(notifications.single.verifiedLabel, 'Checked group');
    expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
  });

  final key1 = base64Encode(List.filled(32, 1));
  final key2 = base64Encode(List.filled(32, 2));
  Future<Chat> groupState({
    bool authorized = true,
    int members = 2,
    bool deleted = false,
  }) async {
    final app = ChatInboundApplicationComposition.create(
      storage: storage,
      runtime: runtime,
      account: _Account(),
      profile: _Profile(),
      summaryStore: summaries,
    );
    applications.add(app);
    final group = Chat(
      peerId: 'group:state',
      name: 'State group',
      isGroup: true,
      ownerPeerId: authorized ? sender.nodeId : 'another-owner',
      memberPeerIds: [
        sender.nodeId,
        recipient.nodeId,
        for (var i = 2; i < members; i++) 'member-$i',
      ],
    );
    await app.state.summaries.persistChatSummary(group);
    if (deleted) {
      await app.state.summaries.rememberDeletedGroup(
        group.peerId,
        deletedByPeerId: recipient.nodeId,
        chat: group,
      );
    }
    await app.state.keys.applyIncomingGroupKey(
      groupId: group.peerId,
      groupKeyBase64: key1,
      keyVersion: 1,
    );
    return group;
  }

  String keyControl({int version = 2, String? key, String? owner}) =>
      '${ChatOutboundCodec.groupKeyPrefix}${jsonEncode({'groupId': 'group:state', 'ownerPeerId': owner ?? sender.nodeId, 'groupKey': key ?? key2, 'keyVersion': version})}';

  test(
    'group direct fallback exposes transport/canonical target mismatch without substitute preview',
    () async {
      final group = await groupState();
      final codec = ChatOutboundCodec(localPeerIdProvider: () => sender.nodeId);
      await seed(
        id: 'canonical:0',
        text: codec.encodeGroupMessagePayload(
          groupChat: group,
          messageId: 'canonical',
          text: 'PRIVATE_GROUP_TEXT',
        ),
      );
      final lines = <String>[];
      final logger = DiagnosticLogger(
        console: lines.add,
        file: lines.add,
        enabled: (_) => true,
      );
      final context = execution(diagnostic: logger.context());
      expect((await pipeline.run(context)).status, InboundRunStatus.completed);
      expect(relay.acked, ['canonical:0']);
      expect(
        (await ChatDatabaseService.instance.getMessagesAsJson(
          group.peerId,
        )).single['id'],
        'canonical',
      );
      final state = applications.last.state;
      // A direct_update selector looks in the direct conversation by envelope ID.
      expect(
        await state.readCommittedNotificationTarget(
          peerId: sender.nodeId,
          messageId: 'canonical:0',
          group: false,
        ),
        isNull,
      );
      // Relabelling the hint as group_update alone cannot create ledger proof.
      expect(
        await state.readCommittedNotificationTarget(
          peerId: group.peerId,
          messageId: 'canonical',
          group: true,
        ),
        isNull,
      );
      final failures = lines
          .map(jsonDecode)
          .whereType<Map>()
          .where(
            (r) =>
                r['event_code'] == 'NOTIFICATION_PRESENTATION' &&
                r['result'] == 'deferred',
          )
          .toList();
      expect(
        failures.map((r) => r['checkpoint']),
        containsAll([
          'notification_target_message',
          'notification_target_ledger',
        ]),
      );
      expect(lines.join(), isNot(contains('PRIVATE_GROUP_TEXT')));
      expect(relay.acked, ['canonical:0']);
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 1);
    },
  );
  GroupKeyService currentKeys() {
    final keys = GroupKeyService.forSecretStateBox(storage.getGroupKeys());
    keys.loadGroup('group:state');
    return keys;
  }

  Future<void> receiptTarget() async {
    await ChatDatabaseService.instance.upsertMessage({
      'id': 'outgoing',
      'peerId': sender.nodeId,
      'senderPeerId': recipient.nodeId,
      'text': 'synthetic outgoing',
      'incoming': false,
      'timestamp': DateTime.now().toIso8601String(),
      'kind': 'text',
    });
  }

  String receiptControl({
    String? senderPeer,
    List<String> ids = const ['outgoing'],
  }) =>
      '${ChatOutboundCodec.messageReceiptPrefix}${jsonEncode({'chatId': recipient.nodeId, 'chatKind': 'direct', 'senderPeerId': senderPeer ?? sender.nodeId, 'messageIds': ids, 'status': 'read', 'atMs': 1000})}';

  test(
    'bounded key rotation commits before ledger/ACK without notification or full enumeration',
    () async {
      final group = await groupState();
      summaries.rejectLoadAll = true;
      final codec = ChatOutboundCodec(localPeerIdProvider: () => sender.nodeId);
      await seed(
        text: codec.encodeGroupKeyPayload(
          groupChat: group,
          groupKeyBase64: key2,
          keyVersion: 2,
          requestAck: true,
          issuedMembers: group.memberPeerIds,
        ),
        kind: 'groupKey',
      );
      relay.beforeAck = () async {
        expect(currentKeys().keyVersionForGroup('group:state'), 2);
        expect(await ledger.contains('message'), true);
        final due = await currentKeys().deliveryStore!.due(
          DateTime.now().millisecondsSinceEpoch,
        );
        expect(due.single.ack, true);
        expect(due.single.peer, sender.nodeId);
        expect(due.single.version, 2);
        expect(await rows(), isEmpty);
      };
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(currentKeys().keyForGroup('group:state'), key2);
      expect(notifications, isEmpty);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(currentKeys().keyVersionForGroup('group:state'), 2);
    },
  );
  for (final failure in [
    'unknown-group',
    'unauthorized',
    'deleted',
    'large-group',
    'stale',
    'conflict',
    'invalid-key',
    'wrong-owner',
  ]) {
    test('bounded key $failure defers without mutation/ledger/ACK', () async {
      if (failure != 'unknown-group') {
        await groupState(
          authorized: failure != 'unauthorized',
          members: failure == 'large-group' ? 257 : 2,
          deleted: failure == 'deleted',
        );
      }
      await seed(
        text: keyControl(
          version: failure == 'stale'
              ? 0
              : failure == 'conflict'
              ? 1
              : 2,
          key: failure == 'invalid-key' ? 'invalid' : null,
          owner: failure == 'wrong-owner' ? 'wrong' : null,
        ),
        kind: 'groupKey',
      );
      expect(
        (await pipeline.run(execution())).status,
        isNot(InboundRunStatus.completed),
      );
      expect(relay.acked, isEmpty);
      expect(await ledger.contains('message'), false);
      expect(
        currentKeys().keyVersionForGroup('group:state'),
        failure == 'unknown-group' ? 0 : 1,
      );
    });
  }
  test(
    'older positive key version cannot roll back newer durable key',
    () async {
      await groupState();
      await seed(text: keyControl(version: 3), kind: 'groupKey');
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      await seed(
        id: 'older',
        text: keyControl(version: 2, key: key1),
        kind: 'groupKey',
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(relay.acked, ['message', 'older']);
      expect(currentKeys().keyVersionForGroup('group:state'), 3);
      expect(await currentKeys().loadKey('group:state', 2), key1);
    },
  );
  test(
    'same version/same key after commit before ledger is idempotent',
    () async {
      await groupState();
      await seed(text: keyControl(), kind: 'groupKey');
      ledger.failCommit = true;
      expect(
        (await pipeline.run(execution())).status,
        isNot(InboundRunStatus.completed),
      );
      expect(relay.acked, isEmpty);
      expect(currentKeys().keyVersionForGroup('group:state'), 2);
      ledger.failCommit = false;
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(currentKeys().keyVersionForGroup('group:state'), 2);
    },
  );
  test(
    'receipt uses authenticated sender and durable outgoing target before ACK',
    () async {
      await receiptTarget();
      await seed(text: receiptControl(), kind: 'receipt');
      relay.beforeAck = () async {
        expect((await rows()).single['readAtByPeer'], {sender.nodeId: 1000});
        expect(await ledger.contains('message'), true);
      };
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 0);
      expect(notifications, isEmpty);
    },
  );
  for (final failure in [
    'spoofed-sender',
    'missing-target',
    'too-many-targets',
  ]) {
    test('receipt $failure defers without ACK', () async {
      await receiptTarget();
      await seed(
        text: receiptControl(
          senderPeer: failure == 'spoofed-sender' ? 'spoof' : null,
          ids: failure == 'missing-target'
              ? ['missing']
              : failure == 'too-many-targets'
              ? List.generate(11, (i) => '$i')
              : ['outgoing'],
        ),
        kind: 'receipt',
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.retryRequired,
      );
      expect(relay.acked, isEmpty);
      expect((await rows()).single['readAtByPeer'], isNull);
    });
  }
  for (final failure in ['membership', 'prekey', 'avatar', 'unknown']) {
    test('$failure workflow stays deferred without ACK', () async {
      await groupState();
      final text = failure == 'membership'
          ? '${ChatOutboundCodec.groupMembersPrefix}${jsonEncode({
              'groupId': 'group:state',
              'ownerPeerId': sender.nodeId,
              'memberPeerIds': [sender.nodeId, recipient.nodeId],
              'action': 'add',
            })}'
          : '{}';
      await seed(
        text: text,
        kind: failure == 'avatar' ? 'profileAvatar' : failure,
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.retryRequired,
      );
      expect(relay.acked, isEmpty);
      expect(await ledger.contains('message'), false);
    });
  }
  test(
    'secure group content before key control defers then decrypts with committed key',
    () async {
      final group = await groupState();
      final keys = currentKeys();
      await keys.applyIncomingGroupKey(
        groupId: group.peerId,
        groupKeyBase64: key2,
        keyVersion: 2,
      );
      final crypto = GroupMessageCryptoService(
        groupKeyService: keys,
        securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
      );
      final cipher = await crypto.encryptGroupText(
        groupId: group.peerId,
        plainText: 'encrypted group text',
      );
      // Synthetic receiver never had v2: remove it from this isolated test DB.
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      CanonicalDatabase.configure(
        db,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      db.execute(
        'UPDATE group_key_current SET key_version=1 WHERE group_id=?',
        [group.peerId],
      );
      db.execute(
        'DELETE FROM group_key_history WHERE group_id=? AND key_version=2',
        [group.peerId],
      );
      db.close();
      await storage.getGroupKeys().putAll({
        'peerlink.group_key.v2.${group.peerId}': key1,
        'peerlink.group_key_version.v2.${group.peerId}': 1,
      });
      await seed(id: 'content', text: cipher!);
      final content = relay.envelopes.single;
      final lines = <String>[];
      final diagnostic = DiagnosticLogger(
        console: lines.add,
        file: lines.add,
        enabled: (_) => true,
      ).context();
      expect(
        (await pipeline.run(execution(diagnostic: diagnostic))).status,
        InboundRunStatus.retryRequired,
      );
      expect(relay.acked, isEmpty);
      final events = lines.map((line) => jsonDecode(line) as Map).toList();
      expect(
        events.any(
          (e) =>
              e['event_code'] == 'CHAT_DURABLE_COMMIT' &&
              e['reason_code'] == 'decrypt_deferred',
        ),
        true,
      );
      expect(
        events.any(
          (e) =>
              e['checkpoint'] == 'group_text_decrypt' &&
              e['reason_code'] == 'authentication_failure',
        ),
        true,
      );
      expect(
        events.any((e) => e['reason_code'] == 'storage_unavailable'),
        false,
      );
      expect(lines.join(), isNot(contains('encrypted group text')));
      await seed(id: 'rotation', text: keyControl(), kind: 'groupKey');
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      relay.envelopes
        ..clear()
        ..add(content);
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      expect(
        (await ChatDatabaseService.instance.getMessagesAsJson(
          group.peerId,
        )).single['text'],
        'encrypted group text',
      );
    },
  );
  for (final groupTarget in [false, true]) {
    test(
      'HTTP target behind unreadable backlog preserves preview and consecutive badges group=$groupTarget',
      () async {
        final group = await groupState();
        final crypto = GroupMessageCryptoService(
          groupKeyService: currentKeys(),
          securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
        );
        final valid = (await crypto.encryptGroupText(
          groupId: group.peerId,
          plainText: 'PRIVATE_OLD',
        ))!;
        final payload =
            jsonDecode(
                  valid.substring(ChatOutboundCodec.groupSecurePrefix.length),
                )
                as Map;
        final tag = base64Decode(payload['mac'] as String)..[0] ^= 1;
        payload['mac'] = base64Encode(tag);
        final unreadable =
            '${ChatOutboundCodec.groupSecurePrefix}${jsonEncode(payload)}';
        final pending = <RelayEnvelope>[];
        final now = DateTime.now().millisecondsSinceEpoch;
        for (var n = 0; n < 11; n++) {
          await seed(
            id: 'old-$n',
            encrypted: false,
            text: unreadable,
            timestampMs: now - 1000 + n,
          );
          pending.add(relay.envelopes.single);
        }
        const targetId = 'new-target';
        final body = groupTarget
            ? (await crypto.encryptGroupText(
                groupId: group.peerId,
                plainText: 'PRIVATE_TARGET_TEXT',
              ))!
            : 'PRIVATE_TARGET_TEXT';
        await seed(
          id: targetId,
          encrypted: !groupTarget,
          text: body,
          timestampMs: now,
        );
        pending.add(relay.envelopes.single);
        await storage.getSettings().put('relay_servers', [
          'https://relay.test',
        ]);
        await storage.getSettings().put(
          'peerlink.notification_text_preview.v1',
          true,
        );
        final cursorKey = 'reliable.relay_cursor.v1.${recipient.nodeId}';
        await storage.getSettings().put(cursorKey, 'ORIGINAL_CURSOR');
        var fetches = 0;
        final acked = <String>[];
        final httpRelay = HttpRelayClient(
          servers: ['https://relay.test'],
          httpClient: MockClient((request) async {
            if (request.url.path == '/health') return http.Response('{}', 200);
            if (request.url.path == '/relay/fetch') {
              fetches++;
              final cursor = request.url.queryParameters['cursor'];
              final index = pending.indexWhere((e) => e.id == cursor);
              final slice = pending.skip(index + 1).take(10).toList();
              return http.Response(
                jsonEncode({
                  'messages': slice.map((e) => e.toJson()).toList(),
                  'cursor': slice.isEmpty ? cursor : slice.last.id,
                }),
                200,
              );
            }
            expect(request.url.path, '/relay/ack');
            final id = (jsonDecode(request.body) as Map)['id'] as String;
            expect(
              await ledger.contains(id),
              true,
            ); // Durable proof precedes ACK.
            acked.add(id);
            return http.Response('{"ok":true}', 200);
          }),
        );
        final target = NotificationMessageHint.fromWire({
          'purpose': 'message_wakeup',
          'type': groupTarget ? 'group_update' : 'direct_update',
          'senderUserId': sender.nodeId,
          'lastSeq': targetId,
          if (groupTarget)
            'groupId': group.peerId
          else
            'directPeerId': recipient.nodeId,
        })!;
        final badgeSnapshots = <int>[];
        final records = <Map<String, Object?>>[];
        final diagnostic = DiagnosticLogger(
          console: (_) {},
          file: (line) => records.add(jsonDecode(line) as Map<String, Object?>),
          enabled: (_) => true,
          processRole: DiagnosticProcessRole.nse,
        ).context();
        Future<InboundRunResult> receive(NotificationMessageHint hint) =>
            IosNseRelayCatchupComposition.run(
              scope: SharedInboundStorage(
                storage,
                recipient,
                recipientSessions,
              ),
              execution: execution(diagnostic: diagnostic),
              notificationTarget: hint,
              relayClient: httpRelay,
              restoreAttachments: false,
              onBadge: badgeSnapshots.add,
              notify: (value) async => notifications.add(value),
            );
        final result = await receive(target);
        expect(fetches, 2);
        expect(result.status, InboundRunStatus.retryRequired);
        expect(result.handled, 1);
        expect(acked, [targetId]);
        for (var n = 0; n < 11; n++) {
          expect(await ledger.contains('old-$n'), false);
        }
        expect(await ledger.contains(targetId), true);
        expect(
          notifications.single.presentation!.body,
          endsWith('PRIVATE_TARGET_TEXT'),
        );
        expect(
          await storage.getSettings().readLatest(cursorKey),
          'ORIGINAL_CURSOR',
        );
        expect(badgeSnapshots, [1]);
        await seed(
          id: 'next-target',
          encrypted: !groupTarget,
          text: body,
          timestampMs: now + 1,
        );
        pending.add(relay.envelopes.single);
        final next = NotificationMessageHint.fromWire({
          'purpose': 'message_wakeup',
          'type': groupTarget ? 'group_update' : 'direct_update',
          'senderUserId': sender.nodeId,
          'lastSeq': 'next-target',
          if (groupTarget)
            'groupId': group.peerId
          else
            'directPeerId': recipient.nodeId,
        })!;
        expect((await receive(next)).status, InboundRunStatus.retryRequired);
        expect(badgeSnapshots, [1, 2]);
        expect((await receive(next)).status, InboundRunStatus.retryRequired);
        expect(badgeSnapshots, [1, 2, 2]); // Replay never increments.
        await storage.getCalls().put('items', 'PRIVATE_BADGE_CANARY');
        expect((await receive(next)).status, InboundRunStatus.retryRequired);
        expect(badgeSnapshots, [1, 2, 2]); // Keep original OS badge on failure.
        expect(notifications, hasLength(4));
        expect(
          notifications.every(
            (value) => value.presentation!.body.endsWith('PRIVATE_TARGET_TEXT'),
          ),
          true,
        );
        final badgeEvents = records.where(
          (r) => r['checkpoint'] == 'badge_snapshot',
        );
        expect(
          badgeEvents.where((r) => r['result'] == 'success'),
          hasLength(3),
        );
        expect(badgeEvents.where((r) => r['result'] == 'failed'), hasLength(1));
        expect(
          badgeEvents.singleWhere(
            (r) => r['result'] == 'failed',
          )['reason_code'],
          'integrity_failure',
        );
        expect(
          badgeEvents.every(
            (r) =>
                r['operation_id'] == diagnostic.operationId &&
                r['run_id'] == diagnostic.runId &&
                r['process_role'] == 'nse',
          ),
          true,
        );
        final exported = jsonEncode(records);
        for (final secret in [
          'PRIVATE_TARGET_TEXT',
          'PRIVATE_BADGE_CANARY',
          sender.nodeId,
          recipient.nodeId,
          root.path,
        ]) {
          expect(exported, isNot(contains(secret)));
        }
      },
    );
  }
  for (final groupTarget in [false, true]) {
    for (final mode in [
      'cached',
      'missing',
      'blocked',
      'private',
      'scope',
      'cancel',
      'expired',
    ]) {
      test(
        'offline exact local preview group=$groupTarget mode=$mode',
        () async {
          final group = await groupState();
          final text = groupTarget
              ? (await GroupMessageCryptoService(
                  groupKeyService: currentKeys(),
                  securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
                ).encryptGroupText(
                  groupId: group.peerId,
                  plainText: 'PRIVATE_OFFLINE_TEXT',
                ))!
              : 'PRIVATE_OFFLINE_TEXT';
          await seed(id: 'offline-target', encrypted: !groupTarget, text: text);
          await storage.getSettings().put('relay_servers', [
            'https://relay.test',
          ]);
          await storage.getSettings().put(
            'peerlink.notification_text_preview.v1',
            true,
          );
          final hint = NotificationMessageHint.fromWire({
            'purpose': 'message_wakeup',
            'type': groupTarget ? 'group_update' : 'direct_update',
            'senderUserId': sender.nodeId,
            'lastSeq': 'offline-target',
            if (groupTarget)
              'groupId': group.peerId
            else
              'directPeerId': recipient.nodeId,
          })!;
          final scope = SharedInboundStorage(
            storage,
            recipient,
            recipientSessions,
          );
          final admitted = await IosNseRelayCatchupComposition.run(
            scope: scope,
            execution: execution(),
            notificationTarget: hint,
            relayClient: _MemoryHttpRelay(relay),
            restoreAttachments: false,
            notify: (value) async => notifications.add(value),
          );
          expect(admitted.status, InboundRunStatus.completed);
          expect(await ledger.contains('offline-target'), true);
          notifications.clear();
          final acksBefore = relay.acked.length;
          if (mode == 'blocked') {
            await storage.getSettings().put(
              PeerAccessControlService.blockedPeersKey,
              [
                {'peerId': sender.nodeId},
              ],
            );
          }
          if (mode == 'private') {
            await storage.getSettings().put(
              'peerlink.notification_text_preview.v1',
              false,
            );
          }
          final records = <Map<String, dynamic>>[];
          final diagnostic = DiagnosticLogger(
            console: (_) => throw StateError('PRIVATE_SINK'),
            file: (line) =>
                records.add(jsonDecode(line) as Map<String, dynamic>),
            enabled: (_) => true,
          ).context();
          final offlineExecution = execution(diagnostic: diagnostic);
          var healthRequests = 0;
          final offline = HttpRelayClient(
            servers: ['https://relay.test'],
            httpClient: MockClient((request) async {
              expect(request.url.path, '/health');
              healthRequests++;
              if (mode == 'cancel') offlineExecution.cancellation.cancel();
              if (mode == 'expired') {
                offlineExecution.stop(InboundRunStatus.deadlineReached);
              }
              return http.Response('{}', 503);
            }),
          );
          final selected = mode == 'missing' || mode == 'scope'
              ? NotificationMessageHint.fromWire({
                  'purpose': 'message_wakeup',
                  'type': groupTarget ? 'group_update' : 'direct_update',
                  'senderUserId': sender.nodeId,
                  'lastSeq': mode == 'missing'
                      ? 'absent-target'
                      : 'offline-target',
                  if (groupTarget)
                    'groupId': mode == 'scope' ? 'group:other' : group.peerId
                  else
                    'directPeerId': mode == 'scope'
                        ? 'other-recipient'
                        : recipient.nodeId,
                })!
              : hint;
          final badges = <int>[];
          final result = await IosNseRelayCatchupComposition.run(
            scope: scope,
            execution: offlineExecution,
            notificationTarget: selected,
            relayClient: offline,
            restoreAttachments: false,
            onBadge: badges.add,
            notify: (value) async => notifications.add(value),
          );
          expect(healthRequests, 1);
          expect(
            result.status,
            mode == 'cancel'
                ? InboundRunStatus.cancelled
                : mode == 'expired'
                ? InboundRunStatus.deadlineReached
                : InboundRunStatus.networkUnavailable,
          );
          if (mode == 'cached' || mode == 'private') {
            expect(notifications, hasLength(1));
            final presentation = notifications.single.presentation!;
            expect(
              presentation.body.contains('PRIVATE_OFFLINE_TEXT'),
              mode == 'cached',
            );
          } else {
            expect(notifications, isEmpty);
          }
          expect(badges, mode == 'cancel' || mode == 'expired' ? isEmpty : [1]);
          expect(
            relay.acked.length,
            acksBefore,
          ); // A local projection never ACKs again.
          expect(await ledger.contains('offline-target'), true);
          final exported = jsonEncode(records);
          for (final secret in [
            'PRIVATE',
            sender.nodeId,
            recipient.nodeId,
            root.path,
            'relay.test',
          ]) {
            expect(exported, isNot(contains(secret)));
          }
          if (mode != 'cancel' && mode != 'expired') {
            final targetEvents = records.where(
              (r) => r['checkpoint'] == 'notification_target_read',
            );
            expect(targetEvents, isNotEmpty);
            expect(
              targetEvents.every(
                (r) =>
                    r['operation_id'] == diagnostic.operationId &&
                    r['run_id'] == diagnostic.runId,
              ),
              true,
            );
          }
        },
      );
    }
  }
  for (final targetDeferred in [false, true]) {
    test(
      'unreadable group before direct keeps exact target privacy targetDeferred=$targetDeferred',
      () async {
        final group = await groupState();
        final crypto = GroupMessageCryptoService(
          groupKeyService: currentKeys(),
          securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
        );
        final valid = (await crypto.encryptGroupText(
          groupId: group.peerId,
          plainText: 'PRIVATE_GROUP',
        ))!;
        final payload =
            jsonDecode(
                  valid.substring(ChatOutboundCodec.groupSecurePrefix.length),
                )
                as Map;
        final tag = base64Decode(payload['mac'] as String)..[0] ^= 1;
        payload['mac'] = base64Encode(tag);
        await seed(
          id: 'unreadable-group',
          encrypted: false,
          text: '${ChatOutboundCodec.groupSecurePrefix}${jsonEncode(payload)}',
        );
        final bad = relay.envelopes.single;
        await seed(id: 'good-direct', text: 'PRIVATE_DIRECT');
        relay.envelopes.insert(0, bad);
        await storage.getSettings().put('relay_servers', [
          'https://relay.test',
        ]);
        await storage.getSettings().put(
          'peerlink.notification_text_preview.v1',
          true,
        );
        final target = NotificationMessageHint.fromWire({
          'purpose': 'message_wakeup',
          'type': targetDeferred ? 'group_update' : 'direct_update',
          'senderUserId': sender.nodeId,
          'lastSeq': targetDeferred ? 'unreadable-group' : 'good-direct',
          if (targetDeferred)
            'groupId': group.peerId
          else
            'directPeerId': recipient.nodeId,
        })!;
        final result = await IosNseRelayCatchupComposition.run(
          scope: SharedInboundStorage(storage, recipient, recipientSessions),
          execution: execution(),
          notificationTarget: target,
          relayClient: _MemoryHttpRelay(relay),
          restoreAttachments: false,
          notify: (value) async => notifications.add(value),
        );
        expect(result.status, InboundRunStatus.retryRequired);
        expect(result.handled, 1);
        expect(relay.acked, ['good-direct']);
        expect(await ledger.contains('unreadable-group'), false);
        expect(await ledger.contains('good-direct'), true);
        expect((await rows()).single['text'], 'PRIVATE_DIRECT');
        expect(
          await ChatDatabaseService.instance.getMessagesAsJson(group.peerId),
          isEmpty,
        );
        if (targetDeferred) {
          expect(notifications, isEmpty); // Never substitute another message.
        } else {
          expect(notifications.single.presentation!.body, 'PRIVATE_DIRECT');
        }
      },
    );
  }
  test(
    'cancel after control commit leaves replayable key and no ACK',
    () async {
      await groupState();
      await seed(text: keyControl(), kind: 'groupKey');
      final cancellation = InboundCancellation();
      afterPersist = (_) async => cancellation.cancel();
      expect(
        (await pipeline.run(execution(cancellation: cancellation))).status,
        InboundRunStatus.cancelled,
      );
      await pipeline.waitForIdle();
      expect(currentKeys().keyVersionForGroup('group:state'), 2);
      expect(relay.acked, isEmpty);
      afterPersist = null;
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
    },
  );
  test(
    'atomic bounded key write cannot overwrite a concurrently newer durable version',
    () async {
      await groupState();
      final first = currentKeys();
      final second = currentKeys();
      await second.applyIncomingGroupKey(
        groupId: 'group:state',
        groupKeyBase64: key2,
        keyVersion: 3,
        requireCompareAndSet: true,
      );
      await expectLater(
        first.applyIncomingGroupKey(
          groupId: 'group:state',
          groupKeyBase64: key2,
          keyVersion: 2,
          requireCompareAndSet: true,
        ),
        throwsStateError,
      );
      expect(currentKeys().keyVersionForGroup('group:state'), 3);
    },
  );
  test(
    'protected group-state write failure leaves key ledger and ACK unchanged',
    () async {
      await groupState();
      await seed(text: keyControl(), kind: 'groupKey');
      final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
      CanonicalDatabase.configure(
        db,
        secrets.values[CanonicalDatabase.keyName]!,
      );
      db.execute(
        "CREATE TRIGGER reject_group_key BEFORE INSERT ON group_key_history BEGIN SELECT RAISE(ABORT,'synthetic storage failure'); END",
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.storageUnavailable,
      );
      expect(currentKeys().keyVersionForGroup('group:state'), 1);
      expect(await ledger.contains('message'), false);
      expect(relay.acked, isEmpty);
      db.execute('DROP TRIGGER reject_group_key');
      db.close();
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
    },
  );
  test('cancellation before control commit preserves existing key', () async {
    await groupState();
    await seed(text: keyControl(), kind: 'groupKey');
    final cancellation = InboundCancellation();
    beforePersist = (_) async => cancellation.cancel();
    expect(
      (await pipeline.run(execution(cancellation: cancellation))).status,
      InboundRunStatus.cancelled,
    );
    await pipeline.waitForIdle();
    expect(currentKeys().keyVersionForGroup('group:state'), 1);
    expect(relay.acked, isEmpty);
  });
  test(
    'unknown group sender cannot create membership from encrypted content',
    () async {
      final group = await groupState(authorized: false);
      final app = applications.last;
      group.memberPeerIds = [recipient.nodeId, 'another-owner'];
      await app.state.summaries.persistChatSummary(group);
      final crypto = GroupMessageCryptoService(
        groupKeyService: currentKeys(),
        securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
      );
      await seed(
        text: (await crypto.encryptGroupText(
          groupId: group.peerId,
          plainText: 'unauthorized',
        ))!,
      );
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.retryRequired,
      );
      expect(relay.acked, isEmpty);
      expect(
        await ChatDatabaseService.instance.getMessagesAsJson(group.peerId),
        isEmpty,
      );
    },
  );
  test('missing group key stays deferred without recovery network', () async {
    final group = await groupState();
    final crypto = GroupMessageCryptoService(
      groupKeyService: currentKeys(),
      securePayloadPrefix: ChatOutboundCodec.groupSecurePrefix,
    );
    final encrypted = await crypto.encryptGroupText(
      groupId: group.peerId,
      plainText: 'missing local key',
    );
    await currentKeys().deleteGroupKeys(group.peerId);
    await seed(text: encrypted!);
    expect(
      (await pipeline.run(execution())).status,
      InboundRunStatus.retryRequired,
    );
    expect(relay.acked, isEmpty);
  });
  test('invalid signature cannot mutate control state', () async {
    await groupState();
    await seed(text: keyControl(), kind: 'groupKey');
    final json = relay.envelopes.single.toJson()
      ..['sig'] = base64Encode(List.filled(64, 0));
    relay.envelopes
      ..clear()
      ..add(RelayEnvelope.fromJson(json));
    expect(
      (await pipeline.run(execution())).status,
      isNot(InboundRunStatus.completed),
    );
    expect(currentKeys().keyVersionForGroup('group:state'), 1);
    expect(relay.acked, isEmpty);
  });

  if (Platform.environment['NSE_STATE_ROOT'] != null) {
    test('control process worker', () async {
      final env = Platform.environment;
      final receipt = env['NSE_STATE_CONTROL'] == 'receipt';
      final manifest = File('${root.path}/state-fixture.json');
      if (env['NSE_STATE_ACTION'] == 'prepare') {
        if (receipt) {
          await receiptTarget();
          await seed(text: receiptControl(), kind: 'receipt');
        } else {
          await groupState();
          await seed(text: keyControl(), kind: 'groupKey');
        }
        await manifest.writeAsString(
          jsonEncode({
            'secrets': secrets.values,
            'envelope': relay.envelopes.single.toJson(),
            'key': key2,
          }),
          flush: true,
        );
        return;
      }
      final fixture = jsonDecode(await manifest.readAsString()) as Map;
      relay.envelopes.add(
        RelayEnvelope.fromJson(
          Map<String, dynamic>.from(fixture['envelope'] as Map),
        ),
      );
      Future<void> checkpoint(String phase) async {
        if (phase != env['NSE_STATE_KILL']) return;
        await File('${root.path}/killed-at').writeAsString(phase, flush: true);
        Process.killPid(pid, ProcessSignal.sigkill);
        await Completer<void>().future;
      }

      beforePersist = (_) => checkpoint('beforeControl');
      afterPersist = (_) => checkpoint('afterControl');
      ledger.afterCommit = () => checkpoint('beforeAck');
      relay.beforeAck = () => checkpoint('ackAdmission');
      expect(
        (await pipeline.run(execution())).status,
        InboundRunStatus.completed,
      );
      if (receipt) {
        final outgoing = await ChatDatabaseService.instance.getMessagesAsJson(
          relay.envelopes.single.from,
        );
        expect(outgoing.single['readAtByPeer'], {
          relay.envelopes.single.from: 1000,
        });
      } else {
        expect(currentKeys().keyVersionForGroup('group:state'), 2);
        expect(currentKeys().keyForGroup('group:state'), fixture['key']);
      }
      expect(relay.acked, ['message']);
      expect(await ChatDatabaseService.instance.unreadMessagesCount(), 0);
      expect(await rows(), isEmpty);
    });
  }
}
