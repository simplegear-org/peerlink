import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/signaling/bootstrap_signaling_protocol_controller.dart';
import 'package:peerlink/core/signaling/bootstrap_signaling_runtime_state.dart';

void main() {
  test(
    'received frames and malformed input never escape into diagnostics',
    () async {
      final state = BootstrapSignalingRuntimeState();
      final logs = <String>[];
      final errors = <Object>[];
      final delivered = <Map<String, dynamic>>[];
      final subscription = state.messagesController.stream.listen(
        (message) => delivered.add(message.data),
        onError: (Object error) => errors.add(error),
      );
      final protocol = BootstrapSignalingProtocolController(
        state: state,
        selfPeerId: 'synthetic-self-private',
        protocolVersion: '1',
        heartbeatInterval: const Duration(seconds: 20),
        peersRequestInterval: const Duration(seconds: 15),
        channelCloseTimeout: const Duration(seconds: 1),
        maxSignalAttempts: 6,
        registerProofBuilder: null,
        setError: (_) {},
        setStatus: (_) {},
        resetConnectFailureCircuit: () {},
        resetReconnectAttempt: () {},
        stopReconnectStopwatch: (_) {},
        scheduleReconnect: (_) {},
        handleConnectionFailure: (_) async {},
        newFrameId: () => 'synthetic-frame',
        log: logs.add,
        isUnsupportedPeersRequest: (_) => false,
        isAlreadyRegistered: (_) => false,
        parsePeerNotConnected: (_) => null,
        isCallScopedSignal: (_) => false,
      );
      const canary = 'synthetic-private-token-and-sdp';
      final payload = <String, dynamic>{'sdp': canary, 'token': canary};
      await protocol.handleServerMessage(
        jsonEncode({
          'type': 'signal',
          'payload': {
            'type': canary,
            'from': canary,
            'to': canary,
            'data': payload,
          },
        }),
      );
      await protocol.handleServerMessage(utf8.encode('{"$canary": invalid}'));
      await protocol.handleServerMessage(jsonEncode({'type': canary}));
      await protocol.handleServerMessage(
        jsonEncode({
          'type': 'presence_update',
          'payload': {'peerId': canary, 'status': 'online'},
        }),
      );
      await Future<void>.delayed(Duration.zero);
      expect(delivered, [payload]);
      expect(state.presenceSnapshotPeers, contains(canary));
      expect(logs.join('\n'), isNot(contains(canary)));
      expect(errors, hasLength(1));
      expect(errors.single, isA<FormatException>());
      expect(errors.single.toString(), isNot(contains(canary)));
      expect((errors.single as FormatException).source, isNull);
      await subscription.cancel();
      await state.messagesController.close();
      await state.statusController.close();
      await state.errorController.close();
      await state.peersController.close();
    },
  );
}
