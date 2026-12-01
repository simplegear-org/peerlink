// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// Plugin interface is exercised directly; no additional production dependency.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/features/media/application/local_media_access.dart';
import 'package:peerlink/features/media/application/media_playback_access.dart';
import 'package:peerlink/ui/screens/media_viewer_view.dart';
import 'package:peerlink/ui/widgets/local_media_scope.dart';

class _Video extends VideoPlayerPlatform {
  _Video(this.events, this.failure);
  final List<String> events;
  final String failure;
  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    events.add('create');
    return 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => failure == 'initialize'
      ? Stream.error(PlatformException(code: 'fixture', message: 'fixture'))
      : Stream.value(
          VideoEvent(
            eventType: VideoEventType.initialized,
            duration: const Duration(seconds: 1),
            size: const Size(20, 20),
          ),
        );
  @override
  Future<void> dispose(int playerId) async {
    events.add('decoder-dispose');
    if (failure == 'dispose') throw StateError('fixture');
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {
    events.add('ready');
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Widget buildView(int playerId) => const SizedBox();
}

class _Media extends Fake
    implements LocalMediaAccess, ManagedMediaTemporaryAccess {
  _Media(this.path, this.events);
  final String path;
  final List<String> events;
  Completer<void>? gate;
  final released = Completer<void>();
  @override
  Future<LocalMediaLease> createWritableMedia({
    required String extension,
  }) async {
    events.add('acquire');
    await gate?.future;
    return LocalMediaLease(path, () async {
      events.add('release');
      final file = File(path);
      if (await file.exists()) await file.delete();
      released.complete();
    });
  }
}

class _Playback implements MediaPlaybackAccess {
  _Playback(this.events);
  final List<String> events;
  @override
  Future<void> preparePlayback() async {
    events.add('playback-route');
  }
}

void main() {
  for (final failure in ['none', 'initialize', 'dispose', 'write', 'cancel']) {
    testWidgets('video lease cleanup: $failure', (tester) async {
      final root = Directory.systemTemp.createTempSync('video-cleanup-');
      final events = <String>[];
      final oldPlatform = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = _Video(events, failure);
      final media = _Media(
        failure == 'write'
            ? '${root.path}/missing/input.mp4'
            : '${root.path}/input.mp4',
        events,
      );
      if (failure == 'cancel') media.gate = Completer<void>();
      addTearDown(() {
        VideoPlayerPlatform.instance = oldPlatform;
        root.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: LocalMediaScope(
            access: media,
            playback: _Playback(events),
            child: Scaffold(
              body: MediaVideoPage(
                message: Message(
                  id: 'm',
                  peerId: 'peer',
                  text: '',
                  incoming: false,
                  timestamp: DateTime(2026),
                  kind: MessageKind.file,
                  mimeType: 'video/mp4',
                  fileDataBase64: base64Encode([1, 2, 3]),
                ),
              ),
            ),
          ),
        ),
      );
      // Alternate real I/O with fake-clock microtasks (plugin stream events).
      Future<void> settleIO(bool Function() done) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          });
          await tester.pump();
        }
      }

      await settleIO(
        () => failure == 'cancel'
            ? events.contains('acquire')
            : media.released.isCompleted || events.contains('ready'),
      );
      await tester.pumpWidget(const SizedBox());
      media.gate?.complete();
      await settleIO(() => media.released.isCompleted);
      expect(
        events.where((event) => event == 'release'),
        hasLength(1),
        reason: events.toString(),
      );
      if (failure != 'write') {
        expect(
          events.indexOf('decoder-dispose'),
          lessThan(events.indexOf('release')),
        );
      }
      expect(events.first, 'playback-route');
      if (failure == 'none') {
        expect(events.where((e) => e == 'playback-route'), hasLength(2));
        expect(
          events.indexOf('playback-route'),
          lessThan(events.indexOf('create')),
        );
      }
      expect(File(media.path).existsSync(), isFalse);
      expect(tester.takeException(), isNull);
    });
  }
}
