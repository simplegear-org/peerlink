import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/server_availability.dart';

void main() {
  RelayBlobUploadEnvelope largeBlob() => RelayBlobUploadEnvelope(
    id: 'synthetic-large',
    from: 'alice',
    groupId: 'dm:alice|bob',
    fileName: 'large.bin',
    mimeType: 'application/octet-stream',
    timestampMs: 1000,
    ttlSeconds: 3600,
    payload: Uint8List(2 * 1024 * 1024),
    signature: Uint8List.fromList([11, 22]),
    senderSigningPublicKey: Uint8List.fromList([33, 44]),
  );

  test(
    'chunk upload retries a transient failure without whole-blob fallback',
    () async {
      final chunks = <int, int>{};
      var wholeRequests = 0;
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') return http.Response('', 200);
          if (request.url.path == '/relay/blob/upload/chunk') {
            final index =
                (jsonDecode(request.body) as Map)['chunkIndex'] as int;
            chunks[index] = (chunks[index] ?? 0) + 1;
            return http.Response(
              '',
              index == 1 && chunks[index] == 1 ? 503 : 200,
            );
          }
          if (request.url.path == '/relay/blob/upload/complete') {
            return http.Response('', 200);
          }
          wholeRequests++;
          return http.Response('body too large', 413);
        }),
      );
      await client.storeBlob(largeBlob());
      expect(chunks, {0: 1, 1: 2});
      expect(wholeRequests, 0);
    },
  );

  test(
    'chunk completion rejection preserves failure without whole-blob fallback',
    () async {
      var wholeRequests = 0;
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health' ||
              request.url.path == '/relay/blob/upload/chunk') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/upload/complete') {
            return http.Response('invalid signature', 401);
          }
          wholeRequests++;
          return http.Response('', 200);
        }),
      );
      await expectLater(
        client.storeBlob(largeBlob()),
        throwsA(isA<RelayWriteException>()),
      );
      expect(wholeRequests, 0);
    },
  );

  test('legacy relay without chunk API retains whole-blob fallback', () async {
    var wholeRequests = 0;
    final client = HttpRelayClient(
      servers: ['http://relay.example'],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('', 200);
        if (request.url.path == '/relay/blob/upload/chunk') {
          return http.Response('', 404);
        }
        if (request.url.path == '/relay/blob/upload') {
          wholeRequests++;
          return http.Response('', 200);
        }
        return http.Response('', 500);
      }),
    );
    await client.storeBlob(largeBlob());
    expect(wholeRequests, 1);
  });

  test(
    'completion retries a temporary rejection after all bytes uploaded',
    () async {
      var completions = 0;
      var wholeRequests = 0;
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health' ||
              request.url.path == '/relay/blob/upload/chunk') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/upload/complete') {
            completions++;
            return http.Response('', completions == 1 ? 503 : 200);
          }
          wholeRequests++;
          return http.Response('', 413);
        }),
      );
      await client.storeBlob(largeBlob());
      expect(completions, 2);
      expect(wholeRequests, 0);
    },
  );

  test(
    'persistent chunk failure exhausts bounded retries and retains quorum',
    () async {
      var failedChunks = 0;
      var wholeRequests = 0;
      final client = HttpRelayClient(
        servers: ['http://one.example', 'http://two.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') return http.Response('', 200);
          if (request.url.path == '/relay/blob/upload/chunk') {
            if (request.url.host == 'two.example') {
              failedChunks++;
              return http.Response('', 503);
            }
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/upload/complete') {
            return http.Response('', 200);
          }
          wholeRequests++;
          return http.Response('', 200);
        }),
      );
      await expectLater(
        client.storeBlob(largeBlob()),
        throwsA(
          isA<RelayWriteException>()
              .having((e) => e.receipt.requiredSuccessCount, 'required', 2)
              .having((e) => e.receipt.successfulRelayIds, 'successful', [
                'http://one.example',
              ]),
        ),
      );
      expect(failedChunks, 6); // Two concurrent chunks, three attempts each.
      expect(wholeRequests, 0);
    },
  );

  test(
    'large UTF8 JSON/base64 blob decodes off the caller isolate unchanged',
    () async {
      final bytes = Uint8List.fromList(
        List.generate(3 * 1024 * 1024, (i) => i % 251),
      );
      final body = jsonEncode({
        'id': 'large',
        'fileName': 'видео.mp4',
        'mimeType': 'video/mp4',
        'sizeBytes': bytes.length,
        'payload': base64Encode(bytes),
      });
      final client = HttpRelayClient(
        servers: ['https://relay.example'],
        httpClient: MockClient(
          (request) async => request.url.path == '/health'
              ? http.Response('', 204)
              : http.Response(
                  body,
                  200,
                  headers: {'content-type': 'application/json; charset=utf-8'},
                ),
        ),
      );
      final result = await client.fetchBlob('large');
      expect(result.payload, bytes);
      expect(result.fileName, 'видео.mp4');
      expect(result.sizeBytes, bytes.length);
    },
  );
  late RelayEnvelope sampleEnvelope;

  setUp(() {
    sampleEnvelope = RelayEnvelope(
      id: 'msg1',
      from: 'alice',
      to: 'bob',
      timestampMs: 1000,
      ttlSeconds: 3600,
      payload: Uint8List.fromList([1, 2, 3]),
      signature: Uint8List.fromList([11, 22]),
      senderSigningPublicKey: Uint8List.fromList([33, 44]),
    );
  });

  test('httpsOnly skips non-https server', () {
    final httpOnlyClient = HttpRelayClient(
      servers: ['http://relay.example'],
      httpsOnly: true,
    );
    expect(httpOnlyClient.serverStatuses, isEmpty);

    final httpsClient = HttpRelayClient(
      servers: ['https://relay.example'],
      httpsOnly: true,
    );
    expect(httpsClient.serverStatuses.single.url, 'https://relay.example');
  });

  test('store failover uses fallback server', () async {
    final calls = <Uri>[];
    final client = HttpRelayClient(
      servers: ['http://first.example', 'http://second.example'],
      httpClient: MockClient((request) async {
        calls.add(request.url);
        if (request.url.path == '/health' &&
            request.url.host == 'first.example') {
          return http.Response('error', 500);
        }
        if (request.url.path == '/health') {
          return http.Response('', 204);
        }
        if (request.url.host == 'first.example') {
          return http.Response('unexpected first store', 500);
        }
        return http.Response('', 204);
      }),
    );

    await client.store(sampleEnvelope);

    final healthCalls = calls.where((uri) => uri.path == '/health').toList();
    final storeCalls = calls
        .where((uri) => uri.path == '/relay/store')
        .toList();
    expect(healthCalls.map((uri) => uri.host), <String>[
      'first.example',
      'second.example',
    ]);
    expect(storeCalls, hasLength(1));
    expect(storeCalls.single.host, 'second.example');
  });

  test('store failover treats POST connect error as relay failure', () async {
    final calls = <Uri>[];
    final client = HttpRelayClient(
      servers: [
        'http://first.example',
        'http://second.example',
        'http://third.example',
      ],
      httpClient: MockClient((request) async {
        calls.add(request.url);
        if (request.url.path == '/health') {
          return http.Response('', 204);
        }
        if (request.url.host == 'first.example') {
          throw const HttpException(
            'Connection closed before full header was received',
          );
        }
        return http.Response('', 204);
      }),
    );

    await client.store(sampleEnvelope);

    final storeCalls = calls
        .where((uri) => uri.path == '/relay/store')
        .toList();
    expect(storeCalls.map((uri) => uri.host).toSet(), <String>{
      'first.example',
      'second.example',
      'third.example',
    });
  });

  test(
    'client rejection does not mark a responsive relay unavailable',
    () async {
      var rejectFirstStore = true;
      final client = HttpRelayClient(
        servers: const <String>['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') return http.Response('', 200);
          if (request.url.path == '/relay/store' && rejectFirstStore) {
            rejectFirstStore = false;
            return http.Response('{"error":"invalid signature"}', 401);
          }
          if (request.url.path == '/relay/store') return http.Response('', 200);
          return http.Response('unexpected', 500);
        }),
      );

      await expectLater(
        client.store(sampleEnvelope),
        throwsA(isA<Exception>()),
      );
      expect(client.serverStatuses.single.healthy, isTrue);

      await client.store(sampleEnvelope);
    },
  );

  test(
    'only matching relay delegation denials trigger token recovery',
    () async {
      for (final quorum in [true, false]) {
        final client = HttpRelayClient(
          servers: ['http://a.test', 'http://b.test', 'http://c.test'],
          httpClient: MockClient((request) async {
            if (request.url.path == '/health') return http.Response('', 200);
            final rejected =
                request.url.host == 'a.test' ||
                (quorum && request.url.host == 'b.test');
            return rejected
                ? http.Response('{"error":"admin delegation revoked"}', 403)
                : http.Response('', 503);
          }),
        );
        await expectLater(
          client.updateGroupMembers(
            RelayGroupMembersUpdateEnvelope(
              id: 'id',
              from: 'admin',
              groupId: 'group:g',
              ownerPeerId: 'owner',
              memberPeerIds: ['owner', 'admin'],
              timestampMs: 1,
              ttlSeconds: 60,
              signature: Uint8List(1),
              senderSigningPublicKey: Uint8List(1),
            ),
          ),
          throwsA(
            quorum
                ? isA<RelayAdminDelegationRejected>()
                : isA<RelayWriteException>().having(
                    (e) => e.diagnosticReason.name,
                    'reason',
                    'quorumNotReached',
                  ),
          ),
        );
      }
    },
  );

  test('fetch 4xx keeps a responsive relay available', () async {
    final client = HttpRelayClient(
      servers: const <String>['http://relay.example'],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('', 200);
        if (request.url.path == '/relay/fetch') {
          return http.Response('{"error":"invalid recipient"}', 400);
        }
        return http.Response('unexpected', 500);
      }),
    );

    final result = await client.fetch('bob');

    expect(result.hadSuccessfulServer, isFalse);
    expect(result.allServersUnavailable, isFalse);
    expect(client.serverStatuses.single.healthy, isTrue);
  });

  test('store prioritizes fresh peer relay intersection', () async {
    final calls = <String>[];
    final client = HttpRelayClient(
      servers: [
        'http://sender1.example',
        'http://shared.example',
        'http://sender2.example',
      ],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('', 200);
        if (request.url.path == '/relay/store') {
          calls.add(request.url.host);
          return http.Response('', 200);
        }
        return http.Response('unexpected', 500);
      }),
    );

    await client.store(
      sampleEnvelope,
      preferredServers: const ['http://shared.example'],
    );

    expect(calls.first, 'shared.example');
  });

  test(
    'group-store requires matching membership denials from a quorum',
    () async {
      for (final (replies, matcher) in [
        (
          ['sender', 'sender', 'offline'],
          isA<RelayGroupMembershipRejected>().having(
            (e) => e.diagnosticReason.name,
            'reason',
            'groupSenderNotMember',
          ),
        ),
        (
          ['recipient', 'offline', 'recipient'],
          isA<RelayGroupMembershipRejected>().having(
            (e) => e.diagnosticReason.name,
            'reason',
            'groupRecipientNotMember',
          ),
        ),
        (
          ['sender', 'recipient', 'offline'],
          isA<RelayWriteException>().having(
            (e) => e.diagnosticReason.name,
            'reason',
            'quorumNotReached',
          ),
        ),
      ]) {
        final client = HttpRelayClient(
          servers: ['http://a.test', 'http://b.test', 'http://c.test'],
          httpClient: MockClient((request) async {
            if (request.url.path == '/health') return http.Response('', 200);
            final reply = replies['abc'.indexOf(request.url.host[0])];
            return reply == 'offline'
                ? http.Response('', 503)
                : http.Response(
                    jsonEncode({'error': '$reply is not a group member'}),
                    403,
                  );
          }),
        );
        await expectLater(
          client.storeGroup(
            RelayGroupEnvelope(
              id: 'fixture',
              from: 'sender',
              groupId: 'group:test',
              recipientIds: ['other'],
              timestampMs: 123,
              ttlSeconds: 60,
              payload: Uint8List(1),
              signature: Uint8List(1),
              senderSigningPublicKey: Uint8List(1),
            ),
          ),
          throwsA(matcher),
        );
      }
    },
  );

  test(
    'direct and group text replicate across one, two and three relays',
    () async {
      for (final relayCount in <int>[1, 2, 3]) {
        final stores = <String>[];
        final client = HttpRelayClient(
          servers: List<String>.generate(
            relayCount,
            (index) => 'http://relay${index + 1}.example',
          ),
          httpClient: MockClient((request) async {
            if (request.url.path == '/health') return http.Response('', 200);
            if (request.url.path == '/relay/store' ||
                request.url.path == '/relay/group/store') {
              stores.add('${request.url.path}:${request.url.host}');
              return http.Response('', 200);
            }
            return http.Response('unexpected', 500);
          }),
        );

        await client.store(sampleEnvelope);
        await client.storeGroup(
          RelayGroupEnvelope(
            id: 'group-$relayCount',
            from: 'alice',
            groupId: 'group-a',
            recipientIds: const <String>['bob'],
            timestampMs: 1000,
            ttlSeconds: 3600,
            payload: Uint8List.fromList(<int>[1]),
            signature: Uint8List.fromList(<int>[2]),
            senderSigningPublicKey: Uint8List.fromList(<int>[3]),
          ),
        );

        expect(
          stores.where((call) => call.startsWith('/relay/store:')),
          hasLength(relayCount),
        );
        expect(
          stores.where((call) => call.startsWith('/relay/group/store:')),
          hasLength(relayCount),
        );
      }
    },
  );

  test(
    'direct and group media replicate across one, two and three relays',
    () async {
      for (final relayCount in <int>[1, 2, 3]) {
        final uploads = <String>[];
        final client = HttpRelayClient(
          servers: List<String>.generate(
            relayCount,
            (index) => 'http://relay${index + 1}.example',
          ),
          httpClient: MockClient((request) async {
            if (request.url.path == '/health') return http.Response('', 200);
            if (request.url.path == '/relay/blob/upload') {
              uploads.add(request.url.host);
              return http.Response('', 200);
            }
            return http.Response('unexpected', 500);
          }),
        );
        Future<RelayBlobStoreReceipt> upload(String groupId) {
          return client.storeBlobWithReceipt(
            RelayBlobUploadEnvelope(
              id: '$groupId-$relayCount',
              from: 'alice',
              groupId: groupId,
              fileName: 'media.bin',
              mimeType: 'application/octet-stream',
              timestampMs: 1000,
              ttlSeconds: 3600,
              payload: Uint8List.fromList(<int>[1]),
              signature: Uint8List.fromList(<int>[2]),
              senderSigningPublicKey: Uint8List.fromList(<int>[3]),
            ),
          );
        }

        final directReceipt = await upload('direct');
        final groupReceipt = await upload('group-a');

        expect(directReceipt.relayServers, hasLength(relayCount));
        expect(groupReceipt.relayServers, hasLength(relayCount));
        expect(uploads, hasLength(relayCount * 2));
      }
    },
  );

  test('fetch returns parsed envelope and cursor', () async {
    final client = HttpRelayClient(
      servers: ['http://relay.example'],
      httpClient: MockClient((request) async {
        final responseBody = jsonEncode({
          'messages': [sampleEnvelope.toJson()],
          'cursor': 'next-cursor',
        });
        return http.Response(
          responseBody,
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );

    final result = await client.fetch('bob', limit: 10);

    expect(result.cursor, 'next-cursor');
    expect(result.messages, hasLength(1));
    expect(result.messages.first.id, sampleEnvelope.id);
  });

  test(
    'fetch deduplicates envelopes and retains all replica locations',
    () async {
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/fetch') {
            return http.Response(
              jsonEncode({
                'messages': [sampleEnvelope.toJson()],
                'cursor': 'next-cursor',
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('unexpected', 500);
        }),
      );

      final result = await client.fetch('bob');

      expect(result.messages, hasLength(1));
      expect(result.fetchedMessages, hasLength(1));
      expect(result.fetchedMessages.single.envelope.id, sampleEnvelope.id);
      expect(result.fetchedMessages.single.relayServers, <String>[
        'http://relay1.example',
        'http://relay2.example',
        'http://relay3.example',
      ]);
    },
  );

  test(
    'targeted ACK reaches every exact replica and tolerates partial failure',
    () async {
      final ackTargets = <String>[];
      final client = HttpRelayClient(
        servers: const <String>[],
        httpClient: MockClient((request) async {
          if (request.url.path == '/relay/ack') {
            ackTargets.add(request.url.host);
            return http.Response(
              request.url.host == 'relay2.example' ? 'offline' : '',
              request.url.host == 'relay2.example' ? 503 : 204,
            );
          }
          return http.Response('unexpected', 500);
        }),
      );

      final receipt = await client.ack(
        RelayAck(
          id: sampleEnvelope.id,
          from: 'bob',
          to: 'bob',
          timestampMs: 2000,
          signature: Uint8List.fromList(<int>[1]),
          senderSigningPublicKey: Uint8List.fromList(<int>[2]),
        ),
        relayServers: const <String>[
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
      );

      expect(
        ackTargets,
        containsAll(<String>[
          'relay1.example',
          'relay2.example',
          'relay3.example',
        ]),
      );
      expect(receipt.successfulServerUrls, <String>[
        'http://relay1.example',
        'http://relay3.example',
      ]);
      expect(receipt.failedServerUrls, <String>['http://relay2.example']);
    },
  );

  test(
    'fetch never reuses an uncommitted cursor from an earlier response',
    () async {
      final fetchCursors = <String?>[];
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/fetch') {
            fetchCursors.add(request.url.queryParameters['cursor']);
            return http.Response(
              jsonEncode({'messages': const [], 'cursor': 'candidate-1'}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('unexpected', 500);
        }),
      );

      await client.fetch('bob');
      await client.fetch('bob', cursor: 'committed-0');

      expect(fetchCursors, <String?>[null, 'committed-0']);
    },
  );

  test('fetch without configured relays returns empty result', () async {
    final client = HttpRelayClient(servers: const <String>[]);

    final result = await client.fetch('bob', cursor: 'cursor-1', limit: 10);

    expect(result.messages, isEmpty);
    expect(result.cursor, 'cursor-1');
  });

  test('store without configured relays throws relay unavailable', () async {
    final client = HttpRelayClient(servers: const <String>[]);

    await expectLater(
      client.store(sampleEnvelope),
      throwsA(isA<RelayUnavailableException>()),
    );
  });

  test(
    'store with configured but unavailable relays throws relay unavailable',
    () async {
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('offline', 503);
          }
          return http.Response('unexpected', 500);
        }),
      );

      await expectLater(
        client.store(sampleEnvelope),
        throwsA(
          isA<RelayUnavailableException>().having(
            (error) => error.details,
            'details',
            RelayUnavailableException.unavailable,
          ),
        ),
      );
    },
  );

  test(
    'fetch treats closed header connection as transient relay failure',
    () async {
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          throw const HttpException(
            'Connection closed before full header was received',
          );
        }),
      );

      final result = await client.fetch('bob', limit: 10);

      expect(result.messages, isEmpty);
      expect(result.cursor, isNull);
    },
  );

  test(
    'fetch with configured but unavailable relays returns outage result',
    () async {
      final client = HttpRelayClient(
        servers: ['http://relay.example'],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('offline', 503);
          }
          return http.Response('unexpected', 500);
        }),
      );

      final result = await client.fetch('bob', limit: 10);

      expect(result.messages, isEmpty);
      expect(result.hadSuccessfulServer, isFalse);
      expect(result.allServersUnavailable, isTrue);
    },
  );

  test('fetch treats connection refused as transient relay failure', () async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();

    final client = HttpRelayClient(servers: ['http://127.0.0.1:$port']);

    final result = await client.fetch('bob', limit: 10);

    expect(result.messages, isEmpty);
    expect(result.cursor, isNull);
  });

  test(
    'fetchBlob falls back to remaining relays after shortlist 404s',
    () async {
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
          'http://relay4.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/blob-123') {
            if (request.url.host == 'relay4.example') {
              return http.Response(
                jsonEncode({
                  'id': 'blob-123',
                  'fileName': 'hello.txt',
                  'payload': base64Encode(utf8.encode('hello')),
                  'sizeBytes': 5,
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            return http.Response('not found', 404);
          }
          return http.Response('unexpected', 500);
        }),
      );

      final result = await client.fetchBlob('blob-123');

      expect(result.id, 'blob-123');
      expect(result.fileName, 'hello.txt');
      expect(utf8.decode(result.payload), 'hello');
    },
  );

  test('fetchBlob uses relay locations from a blob reference first', () async {
    final requestedHosts = <String>[];
    final client = HttpRelayClient(
      servers: ['http://local-relay.example'],
      httpClient: MockClient((request) async {
        if (request.url.path == '/relay/blob/blob-123') {
          requestedHosts.add(request.url.host);
          if (request.url.host == 'sender-relay.example') {
            return http.Response(
              jsonEncode({
                'id': 'blob-123',
                'fileName': 'hello.txt',
                'payload': base64Encode(utf8.encode('hello')),
                'sizeBytes': 5,
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
        }
        return http.Response('unexpected', 500);
      }),
    );

    final result = await client.fetchBlob(
      'blob-123',
      relayServers: const ['http://sender-relay.example'],
    );

    expect(result.id, 'blob-123');
    expect(requestedHosts, <String>['sender-relay.example']);
  });

  test(
    'fetchBlob falls back to remaining relays after mixed timeout and 404',
    () async {
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
          'http://relay4.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/blob-123') {
            if (request.url.host == 'relay1.example') {
              throw const SocketException('timed out');
            }
            if (request.url.host == 'relay4.example') {
              return http.Response(
                jsonEncode({
                  'id': 'blob-123',
                  'fileName': 'hello.txt',
                  'payload': base64Encode(utf8.encode('hello')),
                  'sizeBytes': 5,
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            return http.Response('not found', 404);
          }
          return http.Response('unexpected', 500);
        }),
      );

      final result = await client.fetchBlob('blob-123');

      expect(result.id, 'blob-123');
      expect(result.fileName, 'hello.txt');
      expect(utf8.decode(result.payload), 'hello');
    },
  );

  test(
    'fetchBlob returns notFound sentinel when all relays return 404',
    () async {
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/missing-blob') {
            return http.Response('not found', 404);
          }
          return http.Response('unexpected', 500);
        }),
      );

      final result = await client.fetchBlob('missing-blob');

      expect(result.isNotFound, isTrue);
      expect(result.id, 'missing-blob');
      expect(result.payload, isEmpty);
    },
  );

  test('fetchBlob does not report download progress for a 404 body', () async {
    final progress = <int>[];
    final client = HttpRelayClient(
      servers: ['http://relay.example'],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') {
          return http.Response('', 200);
        }
        return http.Response('{"error":"blob not found"}', 404);
      }),
    );

    final result = await client.fetchBlob(
      'missing-blob',
      onProgress:
          ({required receivedBytes, required totalBytes, required status}) =>
              progress.add(receivedBytes),
    );

    expect(result.isNotFound, isTrue);
    expect(progress, isEmpty);
  });

  test('storeBlob succeeds with two of three relay replicas', () async {
    final uploads = <String>[];
    final client = HttpRelayClient(
      servers: [
        'http://relay1.example',
        'http://relay2.example',
        'http://relay3.example',
      ],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') {
          return http.Response('', 200);
        }
        if (request.url.path == '/relay/blob/upload') {
          uploads.add(request.url.host);
          return request.url.host == 'relay3.example'
              ? http.Response('offline', 503)
              : http.Response('', 200);
        }
        return http.Response('unexpected', 500);
      }),
    );
    final blob = RelayBlobUploadEnvelope(
      id: 'blob-123',
      from: 'alice',
      groupId: 'dm:alice|bob',
      fileName: 'hello.txt',
      mimeType: 'text/plain',
      timestampMs: 1000,
      ttlSeconds: 3600,
      payload: Uint8List.fromList(utf8.encode('hello')),
      signature: Uint8List.fromList([11, 22]),
      senderSigningPublicKey: Uint8List.fromList([33, 44]),
    );

    await client.storeBlob(blob);

    expect(
      uploads,
      containsAll(<String>[
        'relay1.example',
        'relay2.example',
        'relay3.example',
      ]),
    );
  });

  test(
    'storeBlobWithReceipt returns only successful relay locations',
    () async {
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') return http.Response('', 200);
          if (request.url.path == '/relay/blob/upload') {
            return request.url.host == 'relay3.example'
                ? http.Response('offline', 503)
                : http.Response('', 200);
          }
          return http.Response('unexpected', 500);
        }),
      );
      final receipt = await client.storeBlobWithReceipt(
        RelayBlobUploadEnvelope(
          id: 'blob-123',
          from: 'alice',
          groupId: 'dm:alice|bob',
          fileName: 'a',
          mimeType: null,
          timestampMs: 1,
          ttlSeconds: 1,
          payload: Uint8List(1),
          signature: Uint8List(1),
          senderSigningPublicKey: Uint8List(1),
        ),
      );
      expect(receipt.blobId, 'blob-123');
      expect(receipt.relayServers, [
        'http://relay1.example',
        'http://relay2.example',
      ]);
    },
  );

  test(
    'group membership update accepts one successful replica as degraded',
    () async {
      final client = HttpRelayClient(
        servers: const <String>[
          'http://relay1.example',
          'http://relay2.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') return http.Response('', 200);
          if (request.url.path == '/relay/group/members/update') {
            return request.url.host == 'relay1.example'
                ? http.Response('', 200)
                : http.Response('offline', 503);
          }
          return http.Response('unexpected', 500);
        }),
      );

      final receipt = await client.updateGroupMembers(
        RelayGroupMembersUpdateEnvelope(
          id: 'members-1',
          from: 'admin',
          groupId: 'group-a',
          ownerPeerId: 'owner',
          memberPeerIds: const <String>['owner', 'admin', 'bob'],
          timestampMs: 1000,
          ttlSeconds: 3600,
          signature: Uint8List.fromList(<int>[1]),
          senderSigningPublicKey: Uint8List.fromList(<int>[2]),
          memberAction: 'add',
          changedPeerIds: const <String>['bob'],
        ),
      );

      expect(receipt.successfulRelayIds, <String>['http://relay1.example']);
      expect(receipt.requiredSuccessCount, 2);
      expect(receipt.quorumSatisfied, isFalse);
      expect(receipt.failedRelayReasons.keys, <String>[
        'http://relay2.example',
      ]);
    },
  );

  test('store fails when two of three relay replicas fail', () async {
    final client = HttpRelayClient(
      servers: [
        'http://relay1.example',
        'http://relay2.example',
        'http://relay3.example',
      ],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') {
          return http.Response('', 200);
        }
        if (request.url.path == '/relay/store') {
          return request.url.host == 'relay1.example'
              ? http.Response('', 200)
              : http.Response('offline', 503);
        }
        return http.Response('unexpected', 500);
      }),
    );

    await expectLater(
      client.store(sampleEnvelope),
      throwsA(
        isA<RelayWriteException>()
            .having(
              (error) => error.receipt.objectId,
              'object id',
              sampleEnvelope.id,
            )
            .having(
              (error) => error.receipt.attemptedRelayIds,
              'attempted relays',
              hasLength(3),
            )
            .having(
              (error) => error.receipt.successfulRelayIds,
              'successful relays',
              ['http://relay1.example'],
            )
            .having(
              (error) => error.receipt.failedRelayReasons.keys,
              'failed relays',
              containsAll(<String>[
                'http://relay2.example',
                'http://relay3.example',
              ]),
            )
            .having(
              (error) => error.receipt.quorumSatisfied,
              'quorum',
              isFalse,
            ),
      ),
    );
  });

  test('store receipt lists exact successful replicas after quorum', () async {
    final client = HttpRelayClient(
      servers: const <String>[
        'http://relay1.example',
        'http://relay2.example',
        'http://relay3.example',
      ],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('', 200);
        if (request.url.path == '/relay/store') {
          return request.url.host == 'relay3.example'
              ? http.Response('unavailable', 503)
              : http.Response('', 200);
        }
        return http.Response('unexpected', 500);
      }),
    );

    final receipt = await client.store(sampleEnvelope);

    expect(receipt.objectId, sampleEnvelope.id);
    expect(receipt.requiredSuccessCount, 2);
    expect(receipt.quorumSatisfied, isTrue);
    expect(receipt.successfulRelayIds, <String>[
      'http://relay1.example',
      'http://relay2.example',
    ]);
    expect(receipt.serverUrls, receipt.successfulRelayIds);
    expect(receipt.failedRelayReasons.keys, ['http://relay3.example']);
  });

  test('reports sanitized write receipt to runtime diagnostics', () async {
    final client = HttpRelayClient(
      servers: const <String>['http://relay.example'],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') return http.Response('', 200);
        if (request.url.path == '/relay/store') return http.Response('', 200);
        return http.Response('unexpected', 500);
      }),
    );
    RelayWriteReceipt? reported;
    client.setWriteReceiptReporter((receipt) => reported = receipt);

    final receipt = await client.store(sampleEnvelope);

    expect(reported, same(receipt));
    expect(reported!.successfulRelayIds, ['http://relay.example']);
  });

  test('storeBlob fails when two of three relay replicas fail', () async {
    final client = HttpRelayClient(
      servers: [
        'http://relay1.example',
        'http://relay2.example',
        'http://relay3.example',
      ],
      httpClient: MockClient((request) async {
        if (request.url.path == '/health') {
          return http.Response('', 200);
        }
        if (request.url.path == '/relay/blob/upload') {
          return request.url.host == 'relay1.example'
              ? http.Response('', 200)
              : http.Response('offline', 503);
        }
        return http.Response('unexpected', 500);
      }),
    );
    final blob = RelayBlobUploadEnvelope(
      id: 'blob-123',
      from: 'alice',
      groupId: 'dm:alice|bob',
      fileName: 'hello.txt',
      mimeType: 'text/plain',
      timestampMs: 1000,
      ttlSeconds: 3600,
      payload: Uint8List.fromList(utf8.encode('hello')),
      signature: Uint8List.fromList([11, 22]),
      senderSigningPublicKey: Uint8List.fromList([33, 44]),
    );

    await expectLater(client.storeBlob(blob), throwsA(isA<Exception>()));
  });

  test(
    'chunked storeBlob reports one monotonic replication progress',
    () async {
      final progress = <int>[];
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/upload/chunk' ||
              request.url.path == '/relay/blob/upload/complete') {
            return http.Response('', 200);
          }
          return http.Response('unexpected', 500);
        }),
      );
      final payload = Uint8List(512 * 1024);
      final blob = RelayBlobUploadEnvelope(
        id: 'blob-123',
        from: 'alice',
        groupId: 'dm:alice|bob',
        fileName: 'large.bin',
        mimeType: 'application/octet-stream',
        timestampMs: 1000,
        ttlSeconds: 3600,
        payload: payload,
        signature: Uint8List.fromList([11, 22]),
        senderSigningPublicKey: Uint8List.fromList([33, 44]),
      );

      await client.storeBlob(
        blob,
        onProgress:
            ({required sentBytes, required totalBytes, required status}) =>
                progress.add(sentBytes),
      );

      expect(progress, orderedEquals(progress.toList()..sort()));
      expect(progress.last, payload.length);
      expect(progress.where((bytes) => bytes == payload.length), hasLength(1));
    },
  );

  test(
    'chunked storeBlob excludes a relay that times out mid-upload',
    () async {
      final completedServers = <String>[];
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        httpClient: MockClient((request) async {
          if (request.url.path == '/health') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/upload/chunk' &&
              request.url.host == 'relay1.example') {
            throw const SocketException('timed out');
          }
          if (request.url.path == '/relay/blob/upload/chunk') {
            return http.Response('', 200);
          }
          if (request.url.path == '/relay/blob/upload/complete') {
            completedServers.add(request.url.host);
            return http.Response('', 200);
          }
          return http.Response('unexpected', 500);
        }),
      );
      final blob = RelayBlobUploadEnvelope(
        id: 'blob-123',
        from: 'alice',
        groupId: 'dm:alice|bob',
        fileName: 'large.bin',
        mimeType: 'application/octet-stream',
        timestampMs: 1000,
        ttlSeconds: 3600,
        payload: Uint8List(512 * 1024),
        signature: Uint8List.fromList([11, 22]),
        senderSigningPublicKey: Uint8List.fromList([33, 44]),
      );

      await client.storeBlob(blob);

      expect(completedServers, <String>['relay2.example', 'relay3.example']);
    },
  );

  test(
    'chunked storeBlob temporarily skips a relay after an upload failure',
    () async {
      var failedChunkRequests = 0;
      final available = ServerAvailability.available(checkedAt: DateTime.now());
      final client = HttpRelayClient(
        servers: [
          'http://relay1.example',
          'http://relay2.example',
          'http://relay3.example',
        ],
        availabilityLookup: (_) => available,
        httpClient: MockClient((request) async {
          if (request.url.path == '/relay/blob/upload/chunk' &&
              request.url.host == 'relay1.example') {
            failedChunkRequests += 1;
            throw const SocketException('timed out');
          }
          if (request.url.path == '/relay/blob/upload/chunk' ||
              request.url.path == '/relay/blob/upload/complete') {
            return http.Response('', 200);
          }
          return http.Response('unexpected', 500);
        }),
      );
      RelayBlobUploadEnvelope blob(String id) => RelayBlobUploadEnvelope(
        id: id,
        from: 'alice',
        groupId: 'dm:alice|bob',
        fileName: 'large.bin',
        mimeType: 'application/octet-stream',
        timestampMs: 1000,
        ttlSeconds: 3600,
        payload: Uint8List(512 * 1024),
        signature: Uint8List.fromList([11, 22]),
        senderSigningPublicKey: Uint8List.fromList([33, 44]),
      );

      await client.storeBlob(blob('blob-1'));
      await client.storeBlob(blob('blob-2'));

      expect(failedChunkRequests, 3);
    },
  );
}
