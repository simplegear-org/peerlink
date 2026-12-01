import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/application/incoming_media_prefetch_policy.dart';
import 'package:peerlink/features/chat/domain/message.dart';

void main() {
  const policy = IncomingMediaPrefetchPolicy();

  Message media({required int? size, required String? mimeType}) => Message(
    id: 'message',
    peerId: 'peer',
    text: 'media',
    incoming: true,
    timestamp: DateTime(2026),
    kind: MessageKind.file,
    fileSizeBytes: size,
    mimeType: mimeType,
  );

  test('allows bounded incoming images audio and video', () {
    expect(policy.allows(media(size: 1024, mimeType: 'image/jpeg')), isTrue);
    expect(policy.allows(media(size: 2048, mimeType: 'audio/ogg')), isTrue);
    expect(
      policy.allows(
        media(
          size: IncomingMediaPrefetchPolicy.maxBackgroundMediaBytes,
          mimeType: 'image/png',
        ),
      ),
      isTrue,
    );
  });

  test('defers unknown oversized and unsupported blobs', () {
    expect(policy.allows(media(size: null, mimeType: 'image/jpeg')), isFalse);
    expect(
      policy.allows(
        media(
          size: IncomingMediaPrefetchPolicy.maxBackgroundMediaBytes + 1,
          mimeType: 'audio/mpeg',
        ),
      ),
      isFalse,
    );
    expect(policy.allows(media(size: 1024, mimeType: 'video/mp4')), isTrue);
    expect(
      policy.allows(media(size: 11 * 1024 * 1024, mimeType: 'video/quicktime')),
      isTrue,
    );
    expect(
      policy.allows(media(size: 1024, mimeType: 'application/octet-stream')),
      isFalse,
    );
  });
}
