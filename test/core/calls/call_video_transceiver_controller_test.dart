import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:peerlink/core/calls/call_video_state.dart';
import 'package:peerlink/core/calls/call_video_transceiver_controller.dart';

void main() {
  test(
    'audio-only peer with no video handles clears stale state without null exception',
    () async {
      final state = CallVideoState();
      final logs = <String>[];
      final peer = _AudioOnlyPeer();
      final controller = CallVideoTransceiverController(
        state: state,
        log: logs.add,
        extractVideoMids: (_) => [],
        getStartedAsOfferer: () => false,
        getPeer: () => peer,
        videoChannelSnapshot: () => 'audio-only',
      );
      await controller.refreshVideoChannelHandles();
      expect(state.videoSendTransceiver, isNull);
      expect(state.videoReceiveTransceiver, isNull);
      expect(logs.where((line) => line.contains('failed')), isEmpty);
      expect(logs.any((line) => line.contains('videoCount=0')), isTrue);
    },
  );
}

class _AudioOnlyPeer implements RTCPeerConnection {
  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
