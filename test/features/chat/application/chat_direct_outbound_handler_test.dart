import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/chat_service.dart';
import 'package:peerlink/features/chat/application/chat_direct_media_crypto_service.dart';
import 'package:peerlink/features/chat/application/chat_direct_outbound_handler.dart';
import 'package:peerlink/features/chat/application/chat_media_outbound_service.dart';
import 'package:peerlink/features/chat/application/chat_outbound_codec.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/core/relay/relay_models.dart';
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/relay_media_transfer_service.dart';

class _Runtime extends Fake implements ChatRuntimeApi {
  _Runtime({required this.receipt, this.failPush = false});

  final ChatSendReceipt receipt;
  final bool failPush;
  var pushCalls = 0;
  final events = <String>[];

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
    return const RelayBlobStoreReceipt(
      blobId: 'blob',
      relayServers: ['https://relay.example'],
    );
  }

  @override
  Future<ChatSendReceipt> sendPayload(
    String targetId, {
    ChatPayloadTargetKind targetKind = ChatPayloadTargetKind.direct,
    List<String>? recipients,
    required String text,
    String kind = 'text',
    String? messageId,
    String? fileName,
    String? mimeType,
    String? transferId,
    int? totalBytes,
    String? replyToMessageId,
    String? replyToSenderPeerId,
    String? replyToSenderLabel,
    String? replyToTextPreview,
    String? replyToKind,
  }) async {
    events.add('reference');
    return receipt;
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
    pushCalls += 1;
    if (failPush) throw StateError('push unavailable');
  }
}

class _MediaOutboundService extends Fake implements ChatMediaOutboundService {}

class _RelayMedia extends Fake implements RelayMediaTransferService {}

void main() {
  for (final failure in ['none', 'thumbnail', 'local', 'reference']) {
    test(
      'video local commit precedes upload; thumbnail cannot fail delivery: $failure',
      () async {
        final runtime = _Runtime(
          receipt: ChatSendReceipt(
            sent: failure != 'reference',
            relayServers: const ['https://relay.example'],
          ),
        );
        var current = Message(
          id: 'message-1',
          peerId: 'peer-1',
          text: 'clip.mp4',
          incoming: false,
          timestamp: DateTime(2026),
          kind: MessageKind.file,
          status: MessageStatus.sending,
        );
        final media = ChatMediaOutboundService(
          facade: runtime,
          relayMediaTransfer: _RelayMedia(),
        );
        final outbound = ChatDirectOutboundHandler(
          facade: runtime,
          outboundCodec: const ChatOutboundCodec(localPeerIdProvider: _peerId),
          mediaOutboundService: media,
          directMediaCryptoService: ChatDirectMediaCryptoService(
            encryptBytes: (_, bytes) async => bytes,
            decryptBytes: (_, bytes) async => bytes,
          ),
        );
        await outbound.sendFile(
          'peer-1',
          messageId: 'message-1',
          fileName: 'clip.mp4',
          fileBytes: Uint8List.fromList([1, 2, 3]),
          fileSizeBytes: 3,
          mimeType: 'video/mp4',
          replySenderLabel: (_, _) => null,
          replyTextPreview: (_) => null,
          replyKind: (_) => null,
          updateFileProgress:
              (
                _,
                _, {
                required sentBytes,
                required totalBytes,
                required statusText,
              }) async {},
          logQueue: (_) {},
          setStatus: (_, _, {error}) {},
          rememberOutgoingRelayMediaState: (_) async =>
              runtime.events.add('ledger'),
          forgetOutgoingRelayMediaState: (_, _) async =>
              runtime.events.add('forget'),
          replaceMessage: (_, _, transform) async {
            current = transform(current);
            runtime.events.add(current.status.name);
          },
          clearProgressUpdate: (_, _) {},
          isTransferCancelled: (_) => false,
          removeCancelledTransfer: (_) => false,
          saveMediaFile:
              ({
                required peerId,
                required messageId,
                required fileName,
                required sourcePath,
              }) async => throw StateError('Unexpected duplicate import'),
          saveMediaBytes:
              ({
                required peerId,
                required messageId,
                required fileName,
                required bytes,
              }) async {
                runtime.events.add('local');
                if (failure == 'local') throw StateError('Local commit failed');
                return 'canonical.plm';
              },
          ensureThumbnail: (_) async {
            runtime.events.add('thumbnail');
            if (failure == 'thumbnail') throw StateError('Decoder unavailable');
            return null;
          },
          removeMessageWithMediaCleanup: (_, _) async {},
          findChat: (_) => null,
          unreadMessagesCount: () => 0,
          setBadgeCount: (_) {},
          notifyMessageUpdated: (_) {},
          transferStatusForError: (_, {required fallback}) => fallback,
        );
        expect(runtime.events.first, 'local');
        if (failure == 'local') {
          expect(runtime.events.contains('upload'), false);
          expect(current.status, MessageStatus.failed);
        } else if (failure == 'reference') {
          expect(current.status, MessageStatus.sending);
          expect(runtime.pushCalls, 0);
          expect(runtime.events.contains('forget'), false);
        } else {
          expect(current.status, MessageStatus.sent);
          expect(
            runtime.events.indexOf('sent'),
            lessThan(runtime.events.indexOf('thumbnail')),
          );
          expect(runtime.events.where((e) => e == 'local'), hasLength(1));
          expect(runtime.pushCalls, 1);
        }
      },
    );
  }
  Message message() => Message(
    id: 'message-1',
    peerId: 'peer-1',
    text: 'hello',
    incoming: false,
    timestamp: DateTime.fromMillisecondsSinceEpoch(1),
    status: MessageStatus.sending,
  );

  ChatDirectOutboundHandler handler(_Runtime runtime) =>
      ChatDirectOutboundHandler(
        facade: runtime,
        outboundCodec: const ChatOutboundCodec(localPeerIdProvider: _peerId),
        mediaOutboundService: _MediaOutboundService(),
        directMediaCryptoService: ChatDirectMediaCryptoService(
          encryptBytes: (_, value) async => Uint8List.fromList(value),
          decryptBytes: (_, value) async => Uint8List.fromList(value),
        ),
      );

  test('does not mark first tick when Relay quorum is not confirmed', () async {
    final runtime = _Runtime(receipt: ChatSendReceipt.empty);
    final statuses = <MessageStatus>[];

    await handler(runtime).sendMessage(
      'peer-1',
      message(),
      updateMessageStatusById: (_, _, status) async => statuses.add(status),
      setStatus: (_, _, {error}) {},
    );

    expect(statuses, [MessageStatus.failed]);
    expect(runtime.pushCalls, 0);
  });

  test('marks first tick after quorum even if Push is unavailable', () async {
    final runtime = _Runtime(
      receipt: const ChatSendReceipt(
        sent: true,
        relayServers: <String>['https://relay.example'],
      ),
      failPush: true,
    );
    final statuses = <MessageStatus>[];

    await handler(runtime).sendMessage(
      'peer-1',
      message(),
      updateMessageStatusById: (_, _, status) async => statuses.add(status),
      setStatus: (_, _, {error}) {},
    );

    expect(runtime.pushCalls, 1);
    expect(statuses, [MessageStatus.sent]);
  });
}

String _peerId() => 'owner-peer';
