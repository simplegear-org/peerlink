import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/features/calls/application/call_proximity_controller.dart';
import 'package:peerlink/features/calls/application/call_proximity_port.dart';

class _Port implements CallProximityPort {
  final events = StreamController<bool>.broadcast(sync: true);
  final starts = <String>[];
  Completer<void>? startGate;
  int stops = 0;
  @override
  Stream<bool> get nearEar => events.stream;
  @override
  Future<void> start(String sessionId) async {
    starts.add(sessionId);
    await startGate?.future;
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

class _Call {
  _Call({bool camera = true, bool speaker = true, bool remote = true}) {
    state = CallState(
      phase: CallPhase.active,
      callId: 'call',
      peerId: 'peer',
      localVideoEnabled: camera,
      remoteVideoEnabled: remote,
      speakerOn: speaker,
    );
    controller = CallProximityController(
      port: port,
      getState: () => state,
      publishNear: (near) {
        state = state.copyWith(proximityNear: near);
        sync();
      },
      setSpeaker: (enabled) async {
        effects.add('speaker:$enabled');
        state = state.copyWith(speakerOn: enabled);
        sync();
      },
      setVideo: (enabled) async {
        effects.add('video:$enabled');
        final callId = state.callId;
        state = state.copyWith(videoToggleInProgress: true);
        sync();
        if (videoGate != null) await videoGate!.future;
        if (failVideo) throw StateError('fixture');
        if (state.callId != callId) return;
        state = state.copyWith(
          localVideoEnabled: enabled,
          videoToggleInProgress: false,
        );
        sync();
      },
      log: diagnostics.add,
    );
    sync();
  }
  final port = _Port();
  late CallState state;
  late final CallProximityController controller;
  final effects = <String>[];
  final diagnostics = <String>[];
  Completer<void>? videoGate;
  bool failVideo = false;
  void sync() => controller.sync(state);
  void sensor(bool near) => port.events.add(near);
  Future<void> dispose() async {
    await controller.dispose();
    await port.events.close();
  }
}

class _Clock {
  Future<void> pump([Duration duration = Duration.zero]) =>
      Future<void>.delayed(duration);
}

void main() {
  test(
    'native sensor configuration coalesces to one operation and latest session',
    () async {
      final tester = _Clock();
      final call = _Call();
      addTearDown(call.dispose);
      await tester.pump();
      call.port.startGate = Completer<void>();
      for (var i = 0; i < 50; i++) {
        call.state = call.state.copyWith(callId: 'new-$i');
        call.sync();
      }
      expect(call.port.starts, ['peer:call', 'peer:new-0']);
      call.port.startGate!.complete();
      await tester.pump();
      expect(call.port.starts, ['peer:call', 'peer:new-0', 'peer:new-49']);
    },
  );
  test(
    'sensor failure exposes controls without restarting a paused camera',
    () async {
      final tester = _Clock();
      final call = _Call();
      addTearDown(call.dispose);
      await tester.pump();
      call.sensor(true);
      await tester.pump(const Duration(milliseconds: 200));
      call.port.events.addError(StateError('fixture'));
      await tester.pump();
      expect(call.state.proximityNear, isFalse);
      expect(call.state.localVideoEnabled, isFalse);
      expect(call.state.speakerOn, isFalse);
      expect(call.effects, ['speaker:false', 'video:false']);
      expect(call.port.stops, 1);
      call.sync();
      await tester.pump();
      expect(call.port.starts, hasLength(1));
    },
  );
  test('near pauses camera and speaker; far restores prior settings', () async {
    final tester = _Clock();
    final call = _Call();
    await tester.pump();
    call.sensor(true);
    await tester.pump(const Duration(milliseconds: 200));
    expect(call.state.proximityNear, isTrue);
    expect(call.state.localVideoEnabled, isFalse);
    expect(call.state.speakerOn, isFalse);
    expect(call.effects, ['speaker:false', 'video:false']);
    call.sensor(false);
    await tester.pump(const Duration(milliseconds: 200));
    expect(call.state.proximityNear, isFalse);
    expect(call.state.localVideoEnabled, isTrue);
    expect(call.state.speakerOn, isTrue);
    expect(call.effects, [
      'speaker:false',
      'video:false',
      'speaker:true',
      'video:true',
    ]);
    await call.dispose();
  });

  test(
    'remote-only video never enables a previously disabled camera',
    () async {
      final tester = _Clock();
      final call = _Call(camera: false, speaker: false);
      addTearDown(call.dispose);
      await tester.pump();
      call.sensor(true);
      await tester.pump(const Duration(milliseconds: 200));
      expect(call.state.proximityNear, isTrue);
      call.sensor(false);
      await tester.pump(const Duration(milliseconds: 200));
      expect(call.effects, isEmpty);
      expect(call.state.localVideoEnabled, isFalse);
      expect(call.state.speakerOn, isFalse);
    },
  );

  test('short sensor noise and duplicate events do not toggle media', () async {
    final tester = _Clock();
    final call = _Call();
    addTearDown(call.dispose);
    await tester.pump();
    call.sensor(true);
    await tester.pump(const Duration(milliseconds: 60));
    call.sensor(false);
    await tester.pump(const Duration(milliseconds: 200));
    expect(call.effects, isEmpty);
    call.sensor(true);
    await tester.pump(const Duration(milliseconds: 200));
    call.sensor(true);
    await tester.pump(const Duration(milliseconds: 200));
    expect(call.effects, ['speaker:false', 'video:false']);
  });

  test(
    'near far near during a pending toggle coalesces without losing restore intent',
    () async {
      final tester = _Clock();
      final call = _Call()..videoGate = Completer<void>();
      addTearDown(call.dispose);
      await tester.pump();
      call.sensor(true);
      await tester.pump(const Duration(milliseconds: 200));
      call.sensor(false);
      await tester.pump(const Duration(milliseconds: 200));
      call.sensor(true);
      await tester.pump(const Duration(milliseconds: 200));
      call.videoGate!.complete();
      await tester.pump();
      expect(call.effects, ['speaker:false', 'video:false']);
      call.videoGate = null;
      call.sensor(false);
      await tester.pump(const Duration(milliseconds: 200));
      expect(call.effects, [
        'speaker:false',
        'video:false',
        'speaker:true',
        'video:true',
      ]);
    },
  );

  test(
    'terminal or replacement session never restores a pending old call',
    () async {
      final tester = _Clock();
      final call = _Call()..videoGate = Completer<void>();
      addTearDown(call.dispose);
      await tester.pump();
      call.sensor(true);
      await tester.pump(const Duration(milliseconds: 200));
      call.state = const CallState(phase: CallPhase.ended);
      call.sync();
      call.state = const CallState(
        phase: CallPhase.active,
        callId: 'new',
        peerId: 'peer',
        localVideoEnabled: true,
        speakerOn: false,
      );
      call.sync();
      call.videoGate!.complete();
      await tester.pump();
      expect(call.effects, ['speaker:false', 'video:false']);
      expect(call.port.starts.last, 'peer:new');
      expect(call.state.localVideoEnabled, isTrue);
      expect(call.state.speakerOn, isFalse);
    },
  );

  test('audio-only calls do not start a sensor lease', () async {
    final tester = _Clock();
    final call = _Call(camera: false, remote: false);
    addTearDown(call.dispose);
    await tester.pump();
    expect(call.port.starts, isEmpty);
    call.sensor(true);
    await tester.pump(const Duration(milliseconds: 200));
    expect(call.effects, isEmpty);
  });

  test('failed media effects have no stats-driven retry loop', () async {
    final tester = _Clock();
    final call = _Call()..failVideo = true;
    addTearDown(call.dispose);
    await tester.pump();
    call.sensor(true);
    await tester.pump(const Duration(milliseconds: 200));
    call.state = call.state.copyWith(videoToggleInProgress: false);
    for (var i = 0; i < 5; i++) {
      call.sync();
      await tester.pump();
    }
    expect(call.effects, ['speaker:false', 'video:false']);
    expect(call.diagnostics, hasLength(1));
  });
}
