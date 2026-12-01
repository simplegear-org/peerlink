// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/composition/ios_nse_real_workload_composition.dart';
import 'package:peerlink/app/composition/ios_nse_relay_catchup_composition.dart';
import 'package:peerlink/app/composition/shared_storage_composition.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/existing_identity_key_store.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:peerlink/features/notifications/domain/verified_notification_presentation.dart';
import 'package:peerlink/features/notifications/application/notification_message_hint.dart';
import 'package:peerlink/features/moderation/application/peer_access_control_service.dart';
import 'package:sqlite3/sqlite3.dart';

class _Secrets implements SecretStore {
  _Secrets(this.values);
  final Map<String, String> values;
  bool readOnly = false;
  int deniedWrites = 0;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (readOnly) {
      deniedWrites++;
      throw CanonicalRelocationFailure(DiagnosticReason.invalidConfiguration);
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// Only the disposable loopback transport uses HTTP. Production normalization
/// and the default composition continue to require the existing HTTPS policy.
class _LoopbackRelay extends HttpRelayClient {
  _LoopbackRelay() : super(servers: const []);
  @override
  void configureServers(List<String> servers) => super.configureServers(
    servers.map((endpoint) {
      final uri = Uri.parse(endpoint);
      if (uri.host != '127.0.0.1') throw StateError('Loopback only');
      return uri.replace(scheme: 'http').toString();
    }).toList(),
  );
}

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  // Loopback sockets require the real IO client, not Flutter's widget HTTP stub.
  for (final scenario in [
    (NseWorkload.w2, NotificationMessageKind.text),
    (NseWorkload.w4, NotificationMessageKind.text),
    (NseWorkload.w5, NotificationMessageKind.photo),
    (NseWorkload.w5, NotificationMessageKind.voice),
    (NseWorkload.w5, NotificationMessageKind.audio),
    (NseWorkload.w5, NotificationMessageKind.file),
    (NseWorkload.w7, NotificationMessageKind.video),
  ]) {
    for (final preview in [false, true]) {
      for (final mode
          in scenario.$1 == NseWorkload.w2 && !preview
              ? [
                  'normal',
                  'ignored-prefix',
                  'one-down',
                  'two-of-three',
                  'timeout',
                  'blocked',
                  'contacts-only',
                  'unknown',
                  'bad-signature',
                  'recipient',
                  'cancel',
                  'expired',
                  'overlap',
                  'shared-wal',
                  'badge-read-target',
                  'badge-calls-failure',
                  'read-only',
                  'read-only-missing',
                  'read-only-changed',
                  'profile-control',
                  'profile-bad-signature',
                  'profile-unknown',
                  'profile-scope',
                  'profile-storage-failure',
                  'profile-wal',
                ]
              : scenario.$1 == NseWorkload.w4 && !preview
              ? [
                  'normal',
                  'ignored-prefix',
                  'group-key-request-prefix',
                  'group-key-ack-prefix',
                  'historical',
                  'shared-wal',
                  'key-update',
                  'group-photo',
                  'group-photo-deferred',
                  'group-text-blob',
                  'group-text-bounded',
                  'group-text-batch',
                  'group-text-history',
                  'group-text-unavailable',
                  'group-text-invalid',
                  'group-text-oversized',
                  'group-text-cancelled',
                  'read-only',
                  'missing-group-key',
                  'oversized-group-meta',
                  'profile-control',
                  'profile-wal',
                ]
              : [
                  'normal',
                  if (scenario.$1 == NseWorkload.w2 ||
                      scenario.$1 == NseWorkload.w4) ...[
                    'ignored-prefix',
                    'group-key-request-prefix',
                    'group-key-ack-prefix',
                  ],
                  if (scenario.$1 == NseWorkload.w4) 'group-text-batch',
                  if (scenario.$1 == NseWorkload.w2 ||
                      scenario.$1 == NseWorkload.w4)
                    'shared-wal',
                  if (scenario.$1 == NseWorkload.w2 ||
                      scenario.$1 == NseWorkload.w4)
                    'profile-control',
                  if (scenario.$1 == NseWorkload.w2 ||
                      scenario.$1 == NseWorkload.w4)
                    'profile-wal',
                ]) {
        test(
          'real HTTP Relay ${scenario.$1.name}/${scenario.$2.name} preview=$preview $mode',
          () async {
            final profileControl = mode.startsWith('profile-');
            final ignoredControl = mode == 'ignored-prefix';
            final groupKeyRequest = mode == 'group-key-request-prefix';
            final groupKeyAck = mode == 'group-key-ack-prefix';
            final deferredControl =
                ignoredControl || groupKeyRequest || groupKeyAck;
            final sharedWal =
                mode == 'shared-wal' ||
                mode == 'profile-wal' ||
                mode == 'badge-read-target';
            final groupBatch = mode == 'group-text-batch';
            final root = await Directory.systemTemp.createTemp(
              'nse-relay-e2e-',
            );
            final diagnosticRoot = await Directory.systemTemp.createTemp(
              'nse-trace-',
            );
            final diagnostics = AppFileLogger.forTesting(
              diagnosticRoot,
              console: (_) {},
            );
            addTearDown(() async {
              await diagnostics.dispose();
              await diagnosticRoot.delete(recursive: true);
            });
            HttpServer? server;
            StorageService? storage;
            HttpClient? upstream;
            final extraServers = <HttpServer>[];
            final media =
                [NseWorkload.w5, NseWorkload.w7].contains(scenario.$1) ||
                mode.startsWith('group-photo');
            try {
              await runNseRealWorkload(
                root,
                scenario.$1,
                preparedRoot: root,
                prepareOnly: true,
                previewEnabled: preview,
                syntheticMediaKind: scenario.$2 == NotificationMessageKind.text
                    ? NotificationMessageKind.photo
                    : scenario.$2,
                checkpoint: (_) async {},
                syntheticHistoricalKey: [
                  'historical',
                  'group-text-history',
                ].contains(mode),
                syntheticKeyUpdate: mode == 'key-update',
                syntheticGroupKeyRequest: groupKeyRequest,
                syntheticGroupKeyAck: groupKeyAck,
                syntheticIgnoredControl: ignoredControl,
                syntheticProfileControl: ignoredControl
                    ? '{"type":"PRIVATE_CANARY_IGNORED"}'
                    : profileControl
                    ? jsonEncode({
                        'type': 'username_update',
                        'v': 1,
                        'username': 'PROFILE_PRIVATE_CANARY',
                        'about': 'ABOUT_PRIVATE_CANARY',
                        'updatedAtMs': 42,
                      })
                    : null,
                syntheticProfileGroupScope: mode == 'profile-scope',
                syntheticGroupPhoto: mode.startsWith('group-photo'),
                syntheticGroupTextBlob: mode.startsWith('group-text'),
                syntheticGroupTextCount: groupBatch ? 2 : 1,
                syntheticRecipientMismatch: mode == 'recipient',
                syntheticRelayGroup: scenario.$1 == NseWorkload.w4,
              );
              final fixture =
                  jsonDecode(
                        await File('${root.path}/fixture.json').readAsString(),
                      )
                      as Map;
              final envelope = (fixture['envelopes'] as List).last as Map;
              if (mode == 'bad-signature') {
                envelope['sig'] = base64Encode(List.filled(64, 0));
              }
              if (mode == 'profile-bad-signature') {
                ((fixture['envelopes'] as List).first as Map)['sig'] =
                    base64Encode(List.filled(64, 0));
                // Isolate rejection; the following valid message must not mask it.
                (fixture['envelopes'] as List).removeLast();
              }
              final realRelay = Platform.environment['PEERLINK_NSE_REAL_RELAY'];
              final useRealRelay =
                  realRelay != null &&
                  scenario.$2 == NotificationMessageKind.text &&
                  mode == 'normal';
              if (useRealRelay) {
                final endpoint = Uri.parse(realRelay);
                expect(endpoint.host, '127.0.0.1');
                upstream = await HttpOverrides.runWithHttpOverrides(
                  () => HttpClient(),
                  _RealHttpOverrides(),
                );
                for (final envelope in fixture['envelopes'] as List) {
                  final request = await upstream!.postUrl(
                    endpoint.resolve(
                      (envelope as Map)['groupId'] == null
                          ? '/relay/store'
                          : '/relay/group/store',
                    ),
                  );
                  request.headers.contentType = ContentType.json;
                  request.write(jsonEncode(envelope));
                  final response = await request.close();
                  expect(response.statusCode, 200);
                  await response.drain<void>();
                }
              }
              final secrets = _Secrets(
                Map<String, String>.from(fixture['secrets'] as Map),
              );
              final db = sqlite3.open(
                '${root.path}/${CanonicalDatabase.relativePath}',
              );
              CanonicalDatabase.configure(
                db,
                secrets.values[CanonicalDatabase.keyName]!,
              );
              addTearDown(db.close);
              if (sharedWal) {
                db.execute('PRAGMA journal_mode=WAL');
                db.execute('PRAGMA wal_autocheckpoint=0');
                db.execute('CREATE TABLE foreground_canary(value INTEGER)');
                db.execute('INSERT INTO foreground_canary VALUES(1)');
              }
              var acks = 0, downloads = 0, notifications = 0, health = 0;
              var fetches = 0;
              final token = InboundCancellation();
              server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
              final failures = <Object>[];
              final subscription = server.listen((request) async {
                try {
                  final Object body;
                  if (useRealRelay &&
                      [
                        '/relay/fetch',
                        '/relay/ack',
                      ].contains(request.uri.path)) {
                    if (request.uri.path == '/relay/ack') {
                      expect(
                        db
                            .select('SELECT COUNT(*) n FROM chat_messages')
                            .single['n'],
                        1,
                      );
                      expect(
                        db
                            .select(
                              'SELECT COUNT(*) n FROM delivered_envelopes',
                            )
                            .single['n'],
                        1,
                      );
                      acks++;
                    }
                    final forward = await upstream!.openUrl(
                      request.method,
                      Uri.parse(realRelay).resolve(request.uri.toString()),
                    );
                    forward.headers.contentType = ContentType.json;
                    await forward.addStream(request);
                    final response = await forward.close();
                    expect(response.statusCode, 200);
                    request.response.statusCode = response.statusCode;
                    await request.response.addStream(response);
                    await request.response.close();
                    return;
                  }
                  switch (request.uri.path) {
                    case '/health':
                      health++;
                      body = {'ok': true};
                    case '/relay/fetch':
                      fetches++;
                      if (sharedWal) {
                        db.execute('INSERT INTO foreground_canary VALUES(2)');
                      }
                      if (mode == 'cancel') token.cancel();
                      expect(request.uri.queryParameters['limit'], '10');
                      body = {
                        'messages': (sharedWal || groupBatch) && fetches > 1
                            ? []
                            : fixture['envelopes'],
                        'cursor': 'must-not-advance',
                      };
                    case '/relay/ack':
                      final ack =
                          jsonDecode(await utf8.decoder.bind(request).join())
                              as Map;
                      expect([
                        'm0',
                        if (groupBatch) 'm1',
                        if (mode == 'key-update') 'k0',
                        if (profileControl) 'p0',
                      ], contains(ack['id']));
                      // Independent keyed connection: committed Chat and ledger,
                      // never an in-memory object or mock persistence callback.
                      if (ack['id'] == 'm0' ||
                          groupBatch && ack['id'] == 'm1') {
                        expect(
                          db
                              .select('SELECT COUNT(*) n FROM chat_messages')
                              .single['n'],
                          groupBatch && ack['id'] == 'm1' ? 2 : 1,
                        );
                        if (mode.startsWith('group-text')) {
                          final stored =
                              jsonDecode(
                                    db.select(
                                          'SELECT payload_json FROM chat_messages WHERE message_id=?',
                                          [ack['id']],
                                        ).single['payload_json']
                                        as String,
                                  )
                                  as Map;
                          expect(stored['text'], 'synthetic text');
                          expect(stored['isRead'], false);
                        }
                      } else if (ack['id'] == 'p0') {
                        // Durable Profile state read independently before ACK.
                        final rows = db.select(
                          'SELECT value_json FROM application_state_nodes '
                          'WHERE path=?',
                          [
                            jsonEncode([
                              'peerlink.remote_profiles.v1',
                              envelope['from'],
                              'displayName',
                            ]),
                          ],
                        );
                        expect(
                          jsonDecode(rows.single['value_json'] as String),
                          'PROFILE_PRIVATE_CANARY',
                        );
                        final stamp = db.select(
                          'SELECT value_json FROM application_state_nodes WHERE path=?',
                          [
                            jsonEncode([
                              'peer_profile_username_updated_at_v1',
                              envelope['from'],
                            ]),
                          ],
                        );
                        expect(
                          jsonDecode(stamp.single['value_json'] as String),
                          42,
                        );
                      } else {
                        expect(
                          db
                              .select(
                                'SELECT key_version FROM group_key_current',
                              )
                              .single['key_version'],
                          2,
                        );
                        expect(
                          db
                              .select(
                                'SELECT COUNT(*) n FROM group_key_history',
                              )
                              .single['n'],
                          2,
                        );
                      }
                      expect(
                        db.select(
                          'SELECT COUNT(*) n FROM delivered_envelopes WHERE envelope_id=?',
                          [ack['id']],
                        ).single['n'],
                        1,
                      );
                      acks++;
                      body = {'ok': true};
                    case '/relay/blob/blob':
                      expect(
                        acks,
                        groupBatch
                            ? lessThan(2)
                            : mode.startsWith('group-text')
                            ? 0
                            : greaterThan(0),
                      );
                      downloads++;
                      if (mode == 'group-text-unavailable') {
                        request.response.statusCode = 404;
                        await request.response.close();
                        return;
                      }
                      if (mode == 'group-text-cancelled') token.cancel();
                      request.response.headers.contentType = ContentType.json;
                      if ([
                        'group-text-invalid',
                        'group-text-oversized',
                      ].contains(mode)) {
                        final blob =
                            jsonDecode(
                                  await File(
                                    '${root.path}/synthetic-relay.json',
                                  ).readAsString(),
                                )
                                as Map;
                        final bytes = mode == 'group-text-oversized'
                            ? List.filled(70 * 1024, 0)
                            : base64Decode(blob['payload'] as String).toList();
                        if (mode == 'group-text-invalid') {
                          bytes[bytes.length - 1] ^= 1;
                        }
                        blob['payload'] = base64Encode(bytes);
                        blob['sizeBytes'] = bytes.length;
                        request.response.write(jsonEncode(blob));
                        await request.response.close();
                        return;
                      }
                      await request.response.addStream(
                        File('${root.path}/synthetic-relay.json').openRead(),
                      );
                      await request.response.close();
                      return;
                    default:
                      throw StateError('Unexpected external effect');
                  }
                  request.response.headers.contentType = ContentType.json;
                  request.response.write(jsonEncode(body));
                  await request.response.close();
                } catch (error) {
                  failures.add(error);
                  request.response.statusCode = 500;
                  await request.response.close();
                }
              });
              addTearDown(subscription.cancel);
              storage = StorageService(
                secretStore: secrets,
                rootDirectoryResolver: () async => root,
              );
              await storage.init();
              if (mode == 'missing-group-key') {
                db.execute('DELETE FROM group_key_current');
                db.execute('DELETE FROM group_key_history');
              }
              if (mode == 'oversized-group-meta') {
                final box = storage.getGroupMeta();
                final meta = Map<String, dynamic>.from(
                  box.get('state.v1') as Map,
                );
                final group = Map<String, dynamic>.from(
                  meta[envelope['groupId']] as Map,
                );
                group['memberPeerIds'] = List.filled(257, 'synthetic-member');
                meta[envelope['groupId'] as String] = group;
                await box.put('state.v1', meta);
              }
              if (mode == 'blocked') {
                await storage.getSettings().put(
                  PeerAccessControlService.blockedPeersKey,
                  [
                    {'peerId': envelope['from']},
                  ],
                );
              }
              if ([
                'contacts-only',
                'unknown',
                'profile-unknown',
              ].contains(mode)) {
                await storage.getSettings().put(
                  PeerAccessControlService.allowMessagesOnlyFromContactsKey,
                  true,
                );
                if (['unknown', 'profile-unknown'].contains(mode)) {
                  await storage.getContacts().delete(
                    envelope['from'] as String,
                  );
                }
              }
              final endpoints = ['http://127.0.0.1:${server.port}'];
              if (['one-down', 'two-of-three', 'timeout'].contains(mode)) {
                final failed = await HttpServer.bind(
                  InternetAddress.loopbackIPv4,
                  0,
                );
                extraServers.add(failed);
                if (mode != 'timeout') {
                  failed.listen((request) async {
                    request.response.statusCode = 503;
                    await request.response.close();
                  });
                } else {
                  // Real socket accepts but never responds. Request-local timeout
                  // must leave enough lifetime for the healthy replica.
                  failed.listen((_) {});
                }
                endpoints.insert(0, 'http://127.0.0.1:${failed.port}');
                if (mode == 'two-of-three') {
                  final replica = await HttpServer.bind(
                    InternetAddress.loopbackIPv4,
                    0,
                  );
                  extraServers.add(replica);
                  replica.listen((request) async {
                    if (request.uri.path == '/relay/ack') {
                      expect(
                        db
                            .select(
                              'SELECT COUNT(*) n FROM delivered_envelopes',
                            )
                            .single['n'],
                        1,
                      );
                      acks++;
                    }
                    request.response.headers.contentType = ContentType.json;
                    request.response.write(
                      jsonEncode(
                        request.uri.path == '/relay/fetch'
                            ? {'messages': fixture['envelopes']}
                            : {'ok': true},
                      ),
                    );
                    await request.response.close();
                  });
                  endpoints.add('http://127.0.0.1:${replica.port}');
                }
              }
              await storage.getSettings().put('relay_servers', endpoints);
              await storage.dispose();
              if (sharedWal) {
                await CanonicalStorageMigration(
                  root: root,
                  key: secrets.values[CanonicalDatabase.keyName]!,
                  secrets: secrets,
                  historicalRoots: const [],
                ).completeDirectSharedRoot();
                // Keep a genuine WAL alive after foreground preparation.
                db.execute('INSERT INTO foreground_canary VALUES(3)');
              }
              storage = StorageService(
                secretStore: secrets,
                rootDirectoryResolver: () async => root,
              );
              await storage.initBoundedInbound(
                settingsKeys: IosNseRelayCatchupComposition.settingsKeys,
                media:
                    media ||
                    mode.startsWith('group-text') && mode != 'group-text-blob',
              );
              if (mode == 'profile-storage-failure') {
                // Actual SQL failure at the final marker, after profile/contact.
                db.execute(
                  "CREATE TRIGGER refuse_profile_marker BEFORE INSERT ON application_state_nodes "
                  "WHEN NEW.path LIKE '%peer_profile_username_updated_at_v1%' "
                  "BEGIN SELECT RAISE(ABORT, 'fixture'); END",
                );
              }
              final identity = IdentityService(
                keyStore: ExistingIdentityKeyStore(secrets),
              );
              await identity.initialize();
              final sessions = SessionManager(
                identity: identity,
                crypto: SessionCrypto(),
                signatures: SignatureService(),
                peerIdentityStore: SecurePeerIdentityStore(secrets: secrets),
              );
              if (mode.startsWith('read-only')) {
                final bundle = Map<String, dynamic>.from(
                  fixture['senderBundle'] as Map,
                );
                if (mode != 'read-only-missing') {
                  final preparationSessions = SessionManager(
                    identity: identity,
                    crypto: SessionCrypto(),
                    signatures: SignatureService(),
                    peerIdentityStore: SecurePeerIdentityStore(
                      secrets: secrets,
                    ),
                  );
                  expect(
                    await preparationSessions.trustPeerIdentityBundleV3(bundle),
                    true,
                  );
                  if (mode == 'read-only-changed') {
                    final store = SecurePeerIdentityStore(secrets: secrets);
                    final prior =
                        jsonDecode(
                              (await store.read(bundle['peerId'] as String))!,
                            )
                            as Map;
                    prior['agreementPublicKey'] = base64Encode(
                      List.filled(32, 7),
                    );
                    await store.write(
                      bundle['peerId'] as String,
                      jsonEncode(prior),
                    );
                  }
                }
                secrets.readOnly = true;
              }
              final protectedBefore = Map.of(secrets.values);
              final scope = SharedInboundStorage(storage, identity, sessions);
              final rejected = [
                'profile-bad-signature',
                'profile-unknown',
                'profile-scope',
                'profile-storage-failure',
                'blocked',
                'unknown',
                'bad-signature',
                'recipient',
                'cancel',
                'expired',
                'read-only-missing',
                'read-only-changed',
                'missing-group-key',
                'oversized-group-meta',
                'group-text-blob',
                'group-text-unavailable',
                'group-text-invalid',
                'group-text-oversized',
                'group-text-cancelled',
              ].contains(mode);
              for (
                var replay = 0;
                replay <
                    (rejected
                        ? 1
                        : sharedWal
                        ? 3
                        : 2);
                replay++
              ) {
                if (sharedWal && replay == 2) {
                  db.execute(
                    mode == 'badge-read-target'
                        ? "UPDATE chat_messages SET payload_json=json_set(payload_json, '\$.isRead', json('true'))"
                        : "DELETE FROM delivered_envelopes WHERE envelope_id='m0'",
                  );
                }
                if (mode == 'badge-calls-failure') {
                  await storage.getCalls().put(
                    'items',
                    replay == 0 ? 'PRIVATE_BADGE_CANARY' : [],
                  );
                }
                final execution = InboundExecution(
                  diagnostic: diagnostics.diagnostics.context(),
                  deadline: DateTime.now().add(
                    mode == 'expired'
                        ? Duration.zero
                        : const Duration(seconds: 18),
                  ),
                  cancellation: token,
                  limits: InboundLimits(
                    maxBytes: 512 * 1024,
                    maxBlobBytes:
                        mode.startsWith('group-text') &&
                            mode != 'group-text-blob'
                        ? 64 * 1024
                        : media
                        ? 8192
                        : 0,
                  ),
                );
                if (sharedWal) {
                  CanonicalStorageMigration(
                    root: root,
                    key: secrets.values[CanonicalDatabase.keyName]!,
                    secrets: secrets,
                    historicalRoots: const [],
                    diagnosticContext: execution.diagnostic,
                  ).admitSharedComplete(onCheckpoint: (_) => execution.check());
                  expect(
                    File(
                      '${root.path}/${CanonicalDatabase.relativePath}-wal',
                    ).lengthSync(),
                    greaterThan(32),
                  );
                }
                final badgeSnapshots = <int>[];
                Future<InboundRunResult> receive({InboundExecution? context}) =>
                    HttpOverrides.runWithHttpOverrides(
                      () => IosNseRelayCatchupComposition.run(
                        scope: scope,
                        onBadge: badgeSnapshots.add,
                        notificationTarget:
                            !sharedWal && !groupBatch && !deferredControl
                            ? null
                            : NotificationMessageHint.fromWire({
                                'type': scenario.$1 == NseWorkload.w4
                                    ? 'group_update'
                                    : 'direct_update',
                                'purpose': 'message_wakeup',
                                'lastSeq': groupBatch ? 'm1' : 'm0',
                                'senderUserId': envelope['from'],
                                if (scenario.$1 == NseWorkload.w4)
                                  'groupId': envelope['groupId']
                                else
                                  'directPeerId': identity.nodeId,
                              }),
                        relayClient: _LoopbackRelay(),
                        execution: context ?? execution,
                        restoreAttachments:
                            !mode.startsWith('group-text') &&
                            mode != 'group-photo-deferred',
                        notify: (notification) async {
                          expect(acks, greaterThan(0));
                          final presentation = notification.presentation!;
                          notifications++;
                          expect(presentation.previewEnabled, preview);
                          if (groupKeyRequest || groupKeyAck) {
                            final group = scenario.$1 == NseWorkload.w4;
                            expect(
                              presentation.title,
                              group ? 'Synthetic group' : 'Synthetic sender',
                            );
                            expect(
                              presentation.body,
                              '${group ? 'Synthetic sender: ' : ''}'
                              '${preview ? 'synthetic text' : 'Сообщение'}',
                            );
                          }
                          expect(
                            presentation.body.contains('synthetic text'),
                            preview &&
                                scenario.$2 == NotificationMessageKind.text,
                          );
                        },
                      ),
                      _RealHttpOverrides(),
                    );
                final outcomes = await Future.wait([
                  receive(),
                  if (mode == 'overlap')
                    receive(
                      context: InboundExecution(
                        deadline: execution.deadline,
                        cancellation: InboundCancellation(),
                        limits: execution.limits,
                      ),
                    ),
                ]);
                final result = outcomes.first;
                var executionActive = true;
                try {
                  execution.check();
                } on InboundStopped {
                  executionActive = false;
                }
                if (mode == 'badge-calls-failure' && replay == 0) {
                  expect(result.status, InboundRunStatus.completed);
                  expect(badgeSnapshots, isEmpty);
                } else if ((executionActive &&
                        outcomes.any(
                          (value) => const {
                            InboundRunStatus.completed,
                            InboundRunStatus.retryRequired,
                            InboundRunStatus.partial,
                          }.contains(value.status),
                        )) ||
                    (sharedWal && replay == 2)) {
                  expect(badgeSnapshots, isNotEmpty);
                  final durable = db
                      .select(
                        'SELECT COALESCE(SUM(unread_count),0) n FROM chat_summaries',
                      )
                      .single['n'];
                  expect(
                    badgeSnapshots.every((value) => value == durable),
                    isTrue,
                  );
                } else {
                  expect(badgeSnapshots, isEmpty);
                }
                if (sharedWal && replay == 2) {
                  expect(result.status, InboundRunStatus.retryRequired);
                  expect(notifications, 2);
                  expect(acks, profileControl ? 2 : 1);
                  expect(
                    db
                        .select('SELECT COUNT(*) n FROM chat_messages')
                        .single['n'],
                    1,
                  );
                  if (mode != 'badge-read-target') {
                    db.execute(
                      "INSERT INTO delivered_envelopes(envelope_id,delivered_at_ms) VALUES('m0',1)",
                    );
                  }
                  break;
                }
                if (mode.startsWith('group-text')) {
                  final staged = await root
                      .list(recursive: true)
                      .where(
                        (entry) =>
                            entry.path.endsWith('.relay') ||
                            RegExp(
                              r'\.relay\.replica[0-9]+$',
                            ).hasMatch(entry.path),
                      )
                      .toList();
                  expect(staged, isEmpty);
                }
                final exported = await diagnostics.readLog();
                expect(exported, isNot(contains('synthetic text')));
                expect(exported, isNot(contains('PROFILE_PRIVATE_CANARY')));
                expect(exported, isNot(contains('ABOUT_PRIVATE_CANARY')));
                expect(exported, isNot(contains('KEY_REQUEST_PRIVATE_CANARY')));
                expect(exported, isNot(contains('group:fixture-key-request')));
                expect(exported, isNot(contains('group:fixture-key-ack')));
                expect(exported, isNot(contains('a' * 64)));
                expect(exported, isNot(contains(root.path)));
                expect(exported, isNot(contains('127.0.0.1')));
                for (final secret in secrets.values.values.where(
                  (value) => value.length > 16,
                )) {
                  expect(exported, isNot(contains(secret)));
                }
                final trace = exported
                    .split('\n')
                    .where((line) => line.startsWith('{'))
                    .map((line) => jsonDecode(line) as Map)
                    .where(
                      (record) =>
                          record['operation_id'] ==
                          execution.diagnostic.operationId,
                    )
                    .toList();
                expect(trace, isNotEmpty);
                expect(
                  trace.every((record) => record['process_role'] == 'nse'),
                  isTrue,
                );
                expect(trace.last['event_code'], 'NSE_RUN');
                if (deferredControl) {
                  final (deferredEnvelopeId, reason) = switch (mode) {
                    'group-key-request-prefix' => (
                      'r0',
                      'inbound_group_key_request_deferred',
                    ),
                    'group-key-ack-prefix' => (
                      'a0',
                      'inbound_group_key_ack_deferred',
                    ),
                    _ => ('p0', 'inbound_dispatch_ignored'),
                  };
                  expect(result.status, InboundRunStatus.retryRequired);
                  expect(executionActive, true);
                  expect(result.handled, 1);
                  expect(notifications, replay + 1);
                  expect(badgeSnapshots, [1]);
                  expect(
                    db.select(
                      'SELECT COUNT(*) n FROM delivered_envelopes WHERE envelope_id=?',
                      [deferredEnvelopeId],
                    ).single['n'],
                    0,
                  );
                  expect(
                    db
                        .select(
                          "SELECT COUNT(*) n FROM delivered_envelopes WHERE envelope_id='m0'",
                        )
                        .single['n'],
                    1,
                  );
                  expect(
                    db
                        .select('SELECT COUNT(*) n FROM chat_messages')
                        .single['n'],
                    1,
                  );
                  expect(
                    trace.where(
                      (record) =>
                          record['event_code'] == 'INBOUND_BATCH' &&
                          record['checkpoint'] == 'inbound_envelope_deferred' &&
                          record['reason_code'] == reason &&
                          record['run_id'] == execution.diagnostic.runId &&
                          record['result'] == 'deferred',
                    ),
                    hasLength(1),
                  );
                  expect(
                    trace.where(
                      (record) =>
                          record['checkpoint'] == 'notification_target_read' &&
                          record['result'] == 'success',
                    ),
                    hasLength(1),
                  );
                  continue;
                }
                if (mode == 'group-text-blob') {
                  expect(downloads, 0);
                  expect(
                    trace,
                    contains(
                      predicate(
                        (Map record) =>
                            record['event_code'] == 'MESSAGE_DECRYPT' &&
                            record['result'] == 'success',
                      ),
                    ),
                  );
                  expect(
                    trace,
                    contains(
                      predicate(
                        (Map record) =>
                            record['event_code'] == 'CHAT_INBOUND_DISPATCH' &&
                            record['reason_code'] == 'media_deferred',
                      ),
                    ),
                  );
                }
                if ([
                  'missing-group-key',
                  'oversized-group-meta',
                ].contains(mode)) {
                  final reason = mode == 'missing-group-key'
                      ? 'group_key_unavailable'
                      : 'bounded_state_limit_exceeded';
                  expect(
                    trace,
                    contains(
                      predicate(
                        (Map record) =>
                            record['event_code'] == 'CHAT_INBOUND_ADMISSION' &&
                            record['reason_code'] == reason,
                      ),
                    ),
                  );
                  expect(
                    trace.where(
                      (record) =>
                          record['event_code'] == 'CHAT_INBOUND_DISPATCH',
                    ),
                    isEmpty,
                  );
                  expect(
                    trace.where(
                      (record) => record['event_code'] == 'RELAY_ACK',
                    ),
                    isEmpty,
                  );
                }
                expect(
                  trace.last['result'],
                  ['cancel', 'group-text-cancelled'].contains(mode)
                      ? 'cancelled'
                      : rejected
                      ? 'deferred'
                      : 'success',
                );
                if (!rejected &&
                    replay == 0 &&
                    mode != 'overlap' &&
                    !profileControl) {
                  int index(String code) => trace.indexWhere(
                    (record) =>
                        record['event_code'] == code &&
                        record['result'] == 'success',
                  );
                  expect(index('CHAT_DURABLE_COMMIT'), greaterThanOrEqualTo(0));
                  expect(
                    index('CHAT_INBOUND_ADMISSION'),
                    greaterThanOrEqualTo(0),
                  );
                  expect(
                    index('CHAT_INBOUND_DISPATCH'),
                    greaterThan(index('CHAT_INBOUND_ADMISSION')),
                  );
                  expect(
                    index('CHAT_INBOUND_FINALIZE'),
                    greaterThan(index('CHAT_INBOUND_DISPATCH')),
                  );
                  expect(
                    index('LEDGER_COMMIT'),
                    greaterThan(index('CHAT_DURABLE_COMMIT')),
                  );
                  expect(
                    index('RELAY_ACK'),
                    greaterThan(index('LEDGER_COMMIT')),
                  );
                  expect(
                    index('NOTIFICATION_PRESENTATION'),
                    greaterThan(index('RELAY_ACK')),
                  );
                }
                if (mode == 'overlap') {
                  expect(outcomes.last.status, InboundRunStatus.completed);
                }
                if (mode == 'timeout') {
                  expect(
                    execution.diagnostics,
                    contains(InboundDiagnostic.relayTimeout),
                  );
                }
                if (['bad-signature', 'recipient'].contains(mode)) {
                  expect(
                    execution.diagnostics,
                    contains(InboundDiagnostic.envelopeAuthenticationFailure),
                  );
                }
                if (mode == 'expired') {
                  expect(
                    execution.diagnostics,
                    contains(InboundDiagnostic.nseExpiration),
                  );
                }
                if (scenario.$1 == NseWorkload.w7) {
                  expect(
                    execution.diagnostics,
                    contains(InboundDiagnostic.mediaDeferred),
                  );
                }
                expect(failures, isEmpty);
                if (rejected) {
                  expect(
                    result.status,
                    ['cancel', 'group-text-cancelled'].contains(mode)
                        ? InboundRunStatus.cancelled
                        : mode == 'expired'
                        ? InboundRunStatus.deadlineReached
                        : mode == 'oversized-group-meta'
                        ? InboundRunStatus.storageUnavailable
                        : InboundRunStatus.retryRequired,
                  );
                  expect(acks, 0);
                  expect(notifications, 0);
                  if (mode.startsWith('read-only')) {
                    expect(secrets.values, protectedBefore);
                    expect(secrets.deniedWrites, 1);
                  }
                  expect(
                    db
                        .select('SELECT COUNT(*) n FROM chat_messages')
                        .single['n'],
                    0,
                  );
                  expect(
                    db
                        .select('SELECT COUNT(*) n FROM delivered_envelopes')
                        .single['n'],
                    0,
                  );
                  if (mode == 'profile-storage-failure') {
                    db.execute('DROP TRIGGER refuse_profile_marker');
                    final retried = await receive(
                      context: InboundExecution(
                        deadline: DateTime.now().add(
                          const Duration(seconds: 18),
                        ),
                        cancellation: InboundCancellation(),
                        diagnostic: diagnostics.diagnostics.context(),
                      ),
                    );
                    expect(retried.status, InboundRunStatus.completed);
                    expect(acks, 2);
                    expect(notifications, 1);
                    expect(
                      db
                          .select('SELECT COUNT(*) n FROM delivered_envelopes')
                          .single['n'],
                      2,
                    );
                    expect(
                      db
                          .select(
                            'SELECT SUM(unread_count) n FROM chat_summaries',
                          )
                          .single['n'],
                      1,
                    );
                  }
                  return;
                }
                expect(
                  health,
                  greaterThan(0),
                  reason:
                      'HTTP health reached; overrides=${HttpOverrides.current}',
                );
                expect(result.status, InboundRunStatus.completed);
                expect(
                  result.handled,
                  (useRealRelay || sharedWal || groupBatch) && replay == 1
                      ? 0
                      : mode == 'key-update' || profileControl || groupBatch
                      ? 2
                      : 1,
                );
              }
              expect(failures, isEmpty);
              if (mode == 'read-only') {
                expect(secrets.values, protectedBefore);
                expect(secrets.deniedWrites, 0);
              }
              expect(
                acks,
                useRealRelay || sharedWal || groupBatch
                    ? profileControl || groupBatch
                          ? 2
                          : 1
                    : [
                        'two-of-three',
                        'key-update',
                        'overlap',
                        'profile-control',
                      ].contains(mode)
                    ? 4
                    : 2,
              );
              expect(
                notifications,
                sharedWal || groupBatch || deferredControl ? 2 : 1,
              );
              expect(
                db
                    .select('SELECT SUM(unread_count) n FROM chat_summaries')
                    .single['n'],
                mode == 'badge-read-target'
                    ? 0
                    : groupBatch
                    ? 2
                    : 1,
              );
              expect(
                downloads,
                groupBatch
                    ? 2
                    : [
                            'group-text-bounded',
                            'group-text-history',
                          ].contains(mode) ||
                          media &&
                              scenario.$1 != NseWorkload.w7 &&
                              mode != 'group-photo-deferred'
                    ? 1
                    : 0,
              );
              expect(
                storage.getSettings().get(
                  'reliable.relay_cursor.v1.${identity.nodeId}',
                ),
                isNull,
              );
              expect(
                db.select('PRAGMA integrity_check').single.values.single,
                'ok',
              );
              expect(
                db.select('SELECT COUNT(*) n FROM chat_messages').single['n'],
                groupBatch ? 2 : 1,
              );
            } finally {
              await storage?.dispose();
              upstream?.close(force: true);
              for (final extra in extraServers) {
                await extra.close(force: true);
              }
              await server?.close(force: true);
              await root.delete(recursive: true);
            }
          },
        );
      }
    }
  }
}
