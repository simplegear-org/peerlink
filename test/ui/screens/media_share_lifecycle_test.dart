// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/media/application/local_media_access.dart';
import 'package:peerlink/ui/screens/chat_screen_media_actions.dart';
import 'package:peerlink/ui/widgets/local_media_scope.dart';

class _Media extends Fake implements LocalMediaAccess, SharedMediaAccess {
  _Media(this.path);
  final String path;
  bool pinned = false;
  int releases = 0;
  @override
  Future<LocalMediaLease> acquireSharedMedia(String? source) async {
    pinned = true;
    return LocalMediaLease(path, () async {
      pinned = false;
      releases++;
    });
  }
}

void main() {
  for (final outcome in ['success', 'cancel', 'error']) {
    testWidgets('share $outcome pins input and releases through share port', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('share-lifecycle-');
      final file = File('${root.path}/fixture.pdf')
        ..writeAsBytesSync([1, 2, 3]);
      final media = _Media(file.path);
      var calls = 0;
      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'share');
        expect(media.pinned, isTrue);
        expect((call.arguments as Map)['paths'], [file.path]);
        calls++;
        if (outcome == 'error') throw PlatformException(code: 'fixture');
        return outcome == 'cancel' ? '' : 'fixture';
      });
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        root.deleteSync(recursive: true);
      });
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: LocalMediaScope(
            access: media,
            child: Builder(
              builder: (value) {
                context = value;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        final sharing = const ChatScreenMediaActions().openFileMessage(
          context: context,
          message: Message(
            id: 'share',
            peerId: 'peer',
            incoming: false,
            timestamp: DateTime(2026),
            text: '',
            kind: MessageKind.file,
            fileName: 'fixture.pdf',
            localFilePath: file.path,
          ),
        );
        if (outcome == 'error') {
          await expectLater(sharing, throwsA(isA<PlatformException>()));
        } else {
          await sharing;
        }
      });
      expect(calls, 1);
      expect(media.pinned, isFalse);
      expect(media.releases, 1);
      expect(file.readAsBytesSync(), [1, 2, 3]);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
