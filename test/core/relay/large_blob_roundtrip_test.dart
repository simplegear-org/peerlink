import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/reliable_codec.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/security/signature_service.dart';

// Opt-in real HTTP / durable Relay interoperability test. Use a disposable local
// relay, never a production endpoint: this stores an 85 MiB synthetic blob.
void main() {
  final endpoint = Platform.environment['PEERLINK_LOCAL_RELAY_SMOKE'];
  test(
    '85 MiB signed blob recovers a late chunk rejection through real local Relay',
    () async {
      final uri = Uri.parse(endpoint!);
      expect(['127.0.0.1', 'localhost', '::1'], contains(uri.host));
      // Inject one temporary rejection near the end of the real upload. Every
      // other request reaches the unmodified Relay with real signature/storage.
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final forwarding = HttpClient();
      addTearDown(() async {
        forwarding.close(force: true);
        await proxy.close(force: true);
      });
      var rejectedLateChunk = false;
      proxy.listen((request) async {
        try {
          final body = await utf8.decoder.bind(request).join();
          if (request.uri.path == '/relay/blob/upload/chunk' &&
              !rejectedLateChunk &&
              (jsonDecode(body)['chunkIndex'] as int) >= 80) {
            rejectedLateChunk = true;
            request.response.statusCode = 503;
            await request.response.close();
            return;
          }
          final upstream = await forwarding.openUrl(
            request.method,
            uri.resolve(request.uri.toString()),
          );
          upstream.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/json',
          );
          if (body.isNotEmpty) upstream.write(body);
          final response = await upstream.close();
          request.response.statusCode = response.statusCode;
          request.response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/json',
          );
          await request.response.addStream(response);
          await request.response.close();
        } catch (error, stack) {
          fail('Local fault proxy failed: $error\n$stack');
        }
      });
      final proxyEndpoint = 'http://127.0.0.1:${proxy.port}';
      final payload = Uint8List(85 * 1024 * 1024);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = i % 251;
      }
      final keys = await Ed25519().newKeyPair();
      final publicKey = await keys.extractPublicKey();
      final id = 'synthetic-85mb-${DateTime.now().microsecondsSinceEpoch}';
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final signatures = SignatureService();
      final signedBytes = buildReliableBlobSignaturePayload(
        id: id,
        from: 'synthetic-sender',
        groupId: 'dm:synthetic-sender|synthetic-receiver',
        fileName: 'synthetic.bin',
        mimeType: 'application/octet-stream',
        timestampMs: timestamp,
        ttlSeconds: 60,
        payload: payload,
      );
      final signature = await signatures.sign(signedBytes, keys);
      final client = HttpRelayClient(servers: [proxyEndpoint]);
      var completedProgress = 0;
      final receipt = await client.storeBlobWithReceipt(
        RelayBlobUploadEnvelope(
          id: id,
          from: 'synthetic-sender',
          groupId: 'dm:synthetic-sender|synthetic-receiver',
          fileName: 'synthetic.bin',
          mimeType: 'application/octet-stream',
          timestampMs: timestamp,
          ttlSeconds: 60,
          payload: payload,
          signature: signature,
          senderSigningPublicKey: Uint8List.fromList(publicKey.bytes),
        ),
        onProgress:
            ({required sentBytes, required totalBytes, required status}) {
              if (sentBytes == totalBytes) completedProgress++;
            },
      );
      expect(receipt.relayServers, [proxyEndpoint]);
      expect(rejectedLateChunk, isTrue);
      expect(completedProgress, 1);
      final downloaded = await client.fetchBlob(id);
      expect(downloaded.payload.length, payload.length);
      expect(
        base64Encode((await Sha256().hash(downloaded.payload)).bytes),
        base64Encode((await Sha256().hash(payload)).bytes),
      );
    },
    skip: endpoint == null
        ? 'Set PEERLINK_LOCAL_RELAY_SMOKE to a disposable local Relay'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
