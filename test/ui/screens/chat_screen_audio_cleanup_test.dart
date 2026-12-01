// SPDX-License-Identifier: MPL-2.0
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:peerlink/features/media/application/local_media_access.dart';
import 'package:peerlink/ui/screens/chat_screen_audio_actions.dart';
import 'package:peerlink/ui/widgets/local_media_scope.dart';

class _Recorder extends Fake implements AudioRecorder {
  bool failDispose = false;
  @override
  Future<bool> hasPermission({bool request = true}) async => true;
  @override
  Future<void> start(RecordConfig config, {required String path}) async {}
  @override
  Future<void> dispose() async {
    if (failDispose) throw StateError('recorder unavailable');
  }
}

class _Media extends Fake
    implements LocalMediaAccess, ManagedMediaTemporaryAccess {
  int releases = 0;
  bool failRelease = false;
  @override
  Future<LocalMediaLease> createWritableMedia({
    required String extension,
  }) async {
    return LocalMediaLease('/synthetic-managed-voice.m4a', () async {
      releases++;
      if (failRelease) throw StateError('unlink unavailable');
    });
  }
}

void main() {
  for (final recorderFails in [false, true]) {
    testWidgets(
      'voice disposal releases plaintext when recorder fails=$recorderFails',
      (tester) async {
        final recorder = _Recorder()..failDispose = recorderFails;
        final media = _Media();
        final actions = ChatScreenAudioActions(audioRecorder: recorder);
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
        await actions.startVoiceRecording(
          context: context,
          isMounted: () => true,
          refresh: () {},
        );
        expect(actions.isRecordingVoice, isTrue);
        if (recorderFails) {
          await expectLater(actions.dispose(), throwsStateError);
        } else {
          await actions.dispose();
        }
        expect(media.releases, 1);
      },
    );
  }
  testWidgets('failed voice lease cleanup can retry disposal', (tester) async {
    final media = _Media()..failRelease = true;
    final actions = ChatScreenAudioActions(audioRecorder: _Recorder());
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
    await actions.startVoiceRecording(
      context: context,
      isMounted: () => true,
      refresh: () {},
    );
    await expectLater(actions.dispose(), throwsStateError);
    media.failRelease = false;
    await actions.dispose();
    expect(media.releases, 2);
  });
}
