// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/application/chat_media_outbound_service.dart';
import 'package:peerlink/features/media/application/local_media_access.dart';

class _Runtime extends Fake implements ChatRuntimeApi {
  _Runtime(this.events, this.failure);
  final List<String> events;
  final String failure;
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
  }) async {
    events.add('upload');
    expect(bytes, [1, 2, 3]);
    expect(events.first, failure == 'memory' ? 'memory' : 'release');
    if (failure == 'upload') throw StateError('fixture');
    return const RelayBlobStoreReceipt(blobId: 'blob', relayServers: []);
  }
}

class _Transfer extends Fake implements RelayMediaTransferService {}

void main() {
  test(
    'whole-blob outbound uses authenticated RAM port without a plaintext lease',
    () async {
      final events = <String>[];
      final service = ChatMediaOutboundService(
        facade: _Runtime(events, 'memory'),
        relayMediaTransfer: _Transfer(),
        acquireMedia: (_) async =>
            throw StateError('No presentation lease allowed'),
        readMediaBytes: (path, maxBytes) async {
          expect(path, 'canonical');
          expect(maxBytes, 3);
          events.add('memory');
          return Uint8List.fromList([1, 2, 3]);
        },
      );
      final result = await service.prepareAndUpload(
        chatPeerId: 'peer',
        messageId: 'm',
        fileName: 'clip.mp4',
        fileBytes: null,
        filePath: 'canonical',
        fileSizeBytes: 3,
        mimeType: 'video/mp4',
        scopeKind: RelayBlobScopeKind.direct,
        targetId: 'peer',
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
      );
      expect(result.blobId, 'blob');
      expect(events, ['memory', 'upload']);
    },
  );
  for (final failure in ['none', 'upload', 'cancel', 'read']) {
    test('outbound scoped input release and retry source: $failure', () async {
      final root = await Directory.systemTemp.createTemp('outbound-lease-');
      addTearDown(() => root.delete(recursive: true));
      final original = File('${root.path}/original.mp4')
        ..writeAsBytesSync([1, 2, 3]);
      final events = <String>[];
      final service = ChatMediaOutboundService(
        facade: _Runtime(events, failure),
        relayMediaTransfer: _Transfer(),
        acquireMedia: (_) async => LocalMediaLease(
          failure == 'read' ? '${root.path}/missing' : original.path,
          () async {
            events.add('release');
          },
        ),
      );
      final result = service.prepareAndUpload(
        chatPeerId: 'peer',
        messageId: 'm',
        fileName: 'clip.mp4',
        fileBytes: null,
        filePath: 'canonical.plm',
        fileSizeBytes: 3,
        mimeType: 'video/mp4',
        scopeKind: RelayBlobScopeKind.direct,
        targetId: 'peer',
        updateFileProgress:
            (
              _,
              _, {
              required sentBytes,
              required totalBytes,
              required statusText,
            }) async {},
        logQueue: (_) {},
        isCancelled: () => failure == 'cancel',
      );
      if (failure == 'none') {
        expect((await result).blobId, 'blob');
      } else {
        await expectLater(result, throwsA(anything));
      }
      expect(events.where((event) => event == 'release'), hasLength(1));
      expect(
        events.contains('upload'),
        failure == 'none' || failure == 'upload',
      );
      expect(await original.readAsBytes(), [1, 2, 3]);
    });
  }
}
