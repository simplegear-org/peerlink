// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/bounded_blob_download.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/chat/application/bounded_group_text_restore.dart';
import 'package:peerlink/features/media/application/bounded_media_storage.dart';
import 'package:peerlink/features/media/application/local_media_access.dart';

class _Stages implements BoundedMediaStorage {
  _Stages(this.root);
  final Directory root;
  int created = 0, released = 0;
  @override
  Future<LocalMediaLease> createEncryptedDownload() async {
    final file = File('${root.path}/${created++}');
    await file.create();
    return LocalMediaLease(file.path, () async {
      await file.delete();
      released++;
    });
  }

  @override
  Future<Uint8List> readEncryptedDownload(String path, int maxBytes) async {
    final file = File(path);
    if (await file.length() > maxBytes) throw StateError('Exceeded cap');
    return file.readAsBytes();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected media operation');
}

/// Simulates NSE expiry after the blob was fully written but before Chat reads it.
class _CancelAfterDownload implements BoundedBlobDownloadPort {
  _CancelAfterDownload(this.delegate, this.cancellation);
  final BoundedBlobDownloadPort delegate;
  final InboundCancellation cancellation;

  @override
  Future<BoundedBlobResult> downloadBlobBounded(
    String blobId,
    InboundExecution execution, {
    required String destination,
    required int maxBytes,
    List<String>? relayServers,
  }) async {
    final result = await delegate.downloadBlobBounded(
      blobId,
      execution,
      destination: destination,
      maxBytes: maxBytes,
      relayServers: relayServers,
    );
    if (result.status == BoundedBlobStatus.complete) cancellation.cancel();
    return result;
  }
}

void main() {
  late Directory root;
  late _Stages storage;
  late HttpRelayClient relay;
  late BoundedGroupTextRestore restore;
  late MockClient client;
  late Uint8List payload;
  late List<String> records;
  var requests = 0, decryptions = 0;
  InboundExecution execution({
    int budget = 64 * 1024,
    Duration duration = const Duration(seconds: 18),
  }) => InboundExecution(
    deadline: DateTime.now().add(duration),
    cancellation: InboundCancellation(),
    limits: InboundLimits(maxBlobBytes: budget),
    diagnostic: DiagnosticLogger(
      console: records.add,
      file: records.add,
      enabled: (_) => true,
    ).context(),
  );
  Future<String> read(InboundExecution context) => restore.restore(
    groupId: 'PRIVATE_GROUP',
    blobId: 'blob',
    execution: context,
  );
  setUp(() async {
    root = await Directory.systemTemp.createTemp('group-text-budget-');
    storage = _Stages(root);
    requests = 0;
    decryptions = 0;
    records = [];
    payload = Uint8List.fromList([
      ...ascii.encode('PLG2'),
      ...utf8.encode('PRIVATE_TEXT'),
    ]);
    client = MockClient((request) async {
      requests++;
      return http.Response(
        jsonEncode({
          'id': 'blob',
          'sizeBytes': payload.length,
          'payload': base64Encode(payload),
        }),
        200,
      );
    });
    relay = HttpRelayClient(
      servers: ['https://relay.test'],
      httpClient: client,
    );
    restore = BoundedGroupTextRestore(
      download: relay,
      storage: storage,
      decrypt: (_, bytes) async {
        decryptions++;
        return Uint8List.sublistView(bytes, 4);
      },
    );
  });
  tearDown(() async {
    client.close();
    await root.delete(recursive: true);
  });

  test(
    'sequential small texts use actual bytes, not the 64 KiB reservation',
    () async {
      final context = execution();
      expect(await read(context), 'PRIVATE_TEXT');
      expect(context.blobBytes, payload.length);
      expect(await read(context), 'PRIVATE_TEXT');
      expect(context.blobBytes, 2 * payload.length);
      expect(requests, 2);
      expect(decryptions, 2);
      expect(storage.released, 2);
      expect(await root.list().toList(), isEmpty);
      expect(records.join(), isNot(contains('PRIVATE_TEXT')));
      expect(records.join(), isNot(contains('PRIVATE_GROUP')));
    },
  );
  test(
    'exact remaining cap is usable; exhausted budget defers before network and replay succeeds',
    () async {
      final context = execution(budget: payload.length * 2);
      await read(context);
      await read(context);
      expect(context.blobBytes, payload.length * 2);
      await expectLater(read(context), throwsA(isA<InboundStopped>()));
      expect(requests, 2);
      expect(storage.created, 2);
      expect(
        records
            .map(jsonDecode)
            .whereType<Map>()
            .any(
              (r) =>
                  r['checkpoint'] == 'group_text_budget' &&
                  r['reason_code'] == 'media_deferred' &&
                  r['operation_id'] == context.diagnostic.operationId &&
                  r['run_id'] == context.diagnostic.runId,
            ),
        true,
      );
      await read(execution());
      expect(requests, 3);
    },
  );
  test(
    'blob exceeding remaining bytes is rejected without decrypt; failed reservation stays charged',
    () async {
      final context = execution(budget: payload.length - 1);
      await expectLater(read(context), throwsA(isA<InboundStopped>()));
      expect(decryptions, 0);
      expect(context.blobBytes, payload.length - 1);
      expect(storage.created, storage.released);
      expect(await root.list().toList(), isEmpty);
    },
  );
  test(
    'expiry immediately after completed download blocks decrypt and cleans stage',
    () async {
      final cancellation = InboundCancellation();
      final context = InboundExecution(
        deadline: DateTime.now().add(const Duration(seconds: 18)),
        cancellation: cancellation,
        limits: const InboundLimits(maxBlobBytes: 64 * 1024),
      );
      final guardedRestore = BoundedGroupTextRestore(
        download: _CancelAfterDownload(relay, cancellation),
        storage: storage,
        decrypt: (_, bytes) async {
          decryptions++;
          return Uint8List.sublistView(bytes, 4);
        },
      );
      await expectLater(
        guardedRestore.restore(
          groupId: 'PRIVATE_GROUP',
          blobId: 'blob',
          execution: context,
        ),
        throwsA(
          isA<InboundStopped>().having(
            (error) => error.status,
            'status',
            InboundRunStatus.cancelled,
          ),
        ),
      );
      expect(requests, 1);
      expect(decryptions, 0);
      expect(storage.created, storage.released);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test('crypto deadline reserve is distinguished before network', () async {
    final context = execution(duration: const Duration(seconds: 2));
    await expectLater(
      read(context),
      throwsA(
        isA<InboundStopped>().having(
          (e) => e.status,
          'status',
          InboundRunStatus.deadlineReached,
        ),
      ),
    );
    expect(requests, 0);
    expect(storage.created, 0);
    expect(
      records
          .map(jsonDecode)
          .whereType<Map>()
          .any(
            (r) =>
                r['checkpoint'] == 'group_text_deadline' &&
                r['reason_code'] == 'nse_expiration',
          ),
      true,
    );
  });
}
