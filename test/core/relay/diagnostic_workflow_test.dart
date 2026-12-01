// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/features/chat/application/chat_media_outbound_service.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';

class _RealHttp extends HttpOverrides {}

class _Runtime extends Fake implements ChatRuntimeApi {
  _Runtime(this.relay);
  final HttpRelayClient relay;
  @override
  Future<RelayBlobStoreReceipt> uploadBlobWithReceipt({
    required RelayBlobScopeKind scopeKind,
    required String targetId,
    required String fileName,
    String? mimeType,
    required Uint8List bytes,
    String? blobId,
    void Function({
      required int sentBytes,
      required int totalBytes,
      required String status,
    })?
    onProgress,
  }) => relay.storeBlobWithReceipt(
    RelayBlobUploadEnvelope(
      id: blobId!,
      from: 'PRIVATE_SENDER',
      groupId: targetId,
      fileName: fileName,
      mimeType: mimeType,
      timestampMs: 1,
      ttlSeconds: 3600,
      payload: bytes,
      signature: Uint8List(64),
      senderSigningPublicKey: Uint8List(32),
    ),
    onProgress: onProgress,
  );
}

void main() {
  test(
    'video: real import and encryption, HTTP 503, preserved source and safe export',
    () async {
      final root = await Directory.systemTemp.createTemp('video-diagnostic-');
      final console = <String>[];
      final logger = AppFileLogger.forTesting(
        Directory('${root.path}/diagnostics'),
        console: console.add,
      );
      final source = File('${root.path}/PRIVATE_video.mp4')
        ..writeAsBytesSync(utf8.encode('PRIVATE_VIDEO_BYTES'));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        request.response.statusCode = request.uri.path == '/health' ? 200 : 503;
        request.response.write('PRIVATE_SERVER_BODY');
        await request.response.close();
      });
      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          final relay = HttpRelayClient(
            servers: ['http://127.0.0.1:${server.port}'],
          );
          final service = ChatMediaOutboundService(
            facade: _Runtime(relay),
            relayMediaTransfer: const RelayMediaTransferService(),
          );
          final cipher = AesGcm.with256bits();
          final key = await cipher.newSecretKey();
          await expectLater(
            logger.diagnostics.context().run(
              () => service.prepareAndUpload(
                chatPeerId: 'PRIVATE_PEER',
                messageId: 'PRIVATE_ID',
                fileName: 'PRIVATE_video.mp4',
                fileBytes: null,
                filePath: source.path,
                fileSizeBytes: source.lengthSync(),
                mimeType: 'video/mp4',
                scopeKind: RelayBlobScopeKind.direct,
                targetId: 'PRIVATE_TARGET',
                updateFileProgress:
                    (
                      _,
                      _, {
                      required sentBytes,
                      required totalBytes,
                      required statusText,
                    }) async {},
                logQueue: (_) {},
                isCancelled: () => false,
                transformPayload: (bytes) async {
                  final encrypted = await cipher.encrypt(bytes, secretKey: key);
                  return Uint8List.fromList([
                    ...encrypted.nonce,
                    ...encrypted.cipherText,
                    ...encrypted.mac.bytes,
                  ]);
                },
              ),
            ),
            throwsA(isA<RelayWriteException>()),
          );
        }, _RealHttp());
        expect(await source.readAsString(), 'PRIVATE_VIDEO_BYTES');
        final exported = await logger.readLog();
        expect(exported, isNot(contains('PRIVATE')));
        expect(exported, isNot(contains(root.path)));
        expect(exported, isNot(contains('127.0.0.1')));
        final records = exported
            .split('\n')
            .where((line) => line.startsWith('{'))
            .map((line) => jsonDecode(line) as Map)
            .toList();
        bool has(String code, String result) => records.any(
          (r) => r['event_code'] == code && r['result'] == result,
        );
        expect(has('MEDIA_IMPORT', 'success'), isTrue);
        expect(has('MEDIA_ENCRYPT', 'success'), isTrue);
        expect(has('RELAY_UPLOAD', 'failed'), isTrue);
        expect(has('MEDIA_PREPARE', 'failed'), isTrue);
        expect(
          records.any(
            (r) =>
                r['http_status'] == 503 &&
                r['reason_code'] == 'http_failure' &&
                r['endpoint_slot'] == 'relay-1',
          ),
          isTrue,
        );
        expect(records.map((r) => r['operation_id']).toSet(), hasLength(1));
        expect(
          records
              .where((r) => r['result'] != 'start')
              .every(
                (r) =>
                    r.containsKey('elapsed_ms') ||
                    r['event_code'] == 'MEDIA_IMPORT',
              ),
          isTrue,
        );
        expect(
          console.where((line) => line.startsWith('{')).toList(),
          exported
              .trim()
              .split('\n')
              .where((line) => line.startsWith('{'))
              .toList(),
        );
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'real Relay 404 failover slots share a trace and end in success',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'failover-diagnostic-',
      );
      final logger = AppFileLogger.forTesting(root, console: (_) {});
      final servers = <HttpServer>[];
      try {
        for (var index = 0; index < 4; index++) {
          final slot = index;
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          servers.add(server);
          server.listen((request) async {
            request.response.headers.contentType = ContentType.json;
            request.response.statusCode =
                request.uri.path == '/health' || slot == 3 ? 200 : 404;
            request.response.write(
              jsonEncode(
                request.uri.path == '/health'
                    ? {'ok': true}
                    : slot != 3
                    ? {'error': 'PRIVATE'}
                    : {
                        'id': 'PRIVATE_BLOB',
                        'fileName': 'PRIVATE.mp4',
                        'mimeType': 'video/mp4',
                        'sizeBytes': 3,
                        'payload': base64Encode([1, 2, 3]),
                      },
              ),
            );
            await request.response.close();
          });
        }
        await HttpOverrides.runWithHttpOverrides(() async {
          final relay = HttpRelayClient(
            servers: servers.map((s) => 'http://127.0.0.1:${s.port}').toList(),
          );
          final blob = await logger.diagnostics.context().run(
            () => relay.fetchBlob('PRIVATE_BLOB'),
          );
          expect(blob.payload, [1, 2, 3]);
        }, _RealHttp());
        final exported = await logger.readLog();
        expect(exported, isNot(contains('PRIVATE')));
        expect(exported, isNot(contains('127.0.0.1')));
        final records = exported
            .split('\n')
            .where((line) => line.startsWith('{'))
            .map((line) => jsonDecode(line) as Map)
            .toList();
        final attempts = records
            .where((r) => r['event_code'] == 'RELAY_ATTEMPT')
            .toList();
        expect(attempts.any((r) => r['reason_code'] == 'not_found'), isTrue);
        expect(
          attempts.any(
            (r) => r['endpoint_slot'] == 'relay-4' && r['result'] == 'success',
          ),
          isTrue,
        );
        expect(records.last['event_code'], 'RELAY_FETCH');
        expect(records.last['result'], 'success');
        expect(records.map((r) => r['operation_id']).toSet(), hasLength(1));
      } finally {
        await logger.dispose();
        for (final server in servers) {
          await server.close(force: true);
        }
        await root.delete(recursive: true);
      }
    },
  );
}
