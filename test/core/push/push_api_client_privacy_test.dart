import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/push/push_api_client.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/identity_service.dart';

class _MemoryKeys implements IdentityKeyStore {
  final _values = <String, String>{};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
  @override
  Future<void> delete(String key) async => _values.remove(key);
}

void main() {
  test('Push response deadline covers an unfinished response body', () async {
    const bearer = 'synthetic-private-push-bearer';
    final identity = IdentityService(keyStore: _MemoryKeys());
    await identity.initialize();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final partialResponseSent = Completer<void>();
    final subscription = server.listen((request) async {
      await request.drain<void>();
      request.response
        ..bufferOutput = false
        ..contentLength = 24
        ..write('partial response');
      await request.response.flush();
      partialResponseSent.complete();
    });
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    final lines = <String>[];
    final context = DiagnosticLogger(
      console: (_) {},
      file: lines.add,
      enabled: (_) => true,
    ).context();
    await expectLater(
      context
          .run(
            () => PushApiClient(requestTimeout: const Duration(seconds: 1))
                .sendPushEvent(
                  baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
                  identity: identity,
                  senderUserId: identity.nodeId,
                  recipientUserIds: ['synthetic-recipient'],
                  payload: {'type': 'group_members_update', 'wakeUpOnly': true},
                  bearerToken: bearer,
                ),
          )
          .timeout(
            const Duration(seconds: 4),
            onTimeout: () => throw StateError('Push response stayed pending'),
          ),
      throwsA(isA<TimeoutException>()),
    );
    expect(partialResponseSent.isCompleted, isTrue);
    final events = lines
        .map((line) => jsonDecode(line) as Map)
        .where((event) => event['event_code'] == 'PUSH_HTTP_RESPONSE')
        .toList();
    expect(events.map((event) => event['result']), ['start', 'failed']);
    expect(events.map((event) => event['operation_id']).toSet(), {
      context.operationId,
    });
    expect(events.last['reason_code'], 'network_timeout');
    expect(lines.join(), isNot(contains(bearer)));
  });

  test(
    'Push HTTP errors do not expose echoed credentials to diagnostics',
    () async {
      const token = 'synthetic-private-push-token';
      final identity = IdentityService(keyStore: _MemoryKeys());
      await identity.initialize();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        await request.drain<void>();
        request.response.statusCode = 400;
        request.response.write('rejected credential: $token');
        await request.response.close();
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });
      await expectLater(
        PushApiClient().unregisterDevice(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          identity: identity,
          userId: identity.nodeId,
          deviceId: 'synthetic-device',
          token: token,
        ),
        throwsA(
          isA<HttpException>()
              .having(
                (error) => error.message,
                'status',
                contains('status=400'),
              )
              .having(
                (error) => error.toString(),
                'privacy',
                isNot(contains(token)),
              ),
        ),
      );
    },
  );
}
