import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/calls/platform/platform_call_proximity_port.dart';

class _Events extends EventChannel {
  _Events(this.source) : super('fixture/proximity-events');
  final Stream<dynamic> source;
  @override
  Stream<dynamic> receiveBroadcastStream([dynamic arguments]) => source;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'session filtering rejects stale, malformed and stopped native events',
    () async {
      const channel = MethodChannel('fixture/proximity-methods');
      final calls = <MethodCall>[];
      final events = StreamController<dynamic>.broadcast(sync: true);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      final port = PlatformCallProximityPort(
        methods: channel,
        events: _Events(events.stream),
      );
      final values = <bool>[];
      final subscription = port.nearEar.listen(values.add);
      await port.start('one');
      events.add({'sessionId': 'one', 'near': true});
      await port.start('two');
      events.add({'sessionId': 'one', 'near': false});
      events.add({'sessionId': 'two', 'near': 'invalid'});
      events.add({'sessionId': 'two', 'near': false});
      await port.stop();
      events.add({'sessionId': 'two', 'near': true});
      expect(values, [true, false]);
      expect(
        calls.map((call) => call.method),
        everyElement('setCallProximityMonitoring'),
      );
      expect(calls.map((call) => call.arguments), [
        {'enabled': true, 'sessionId': 'one'},
        {'enabled': true, 'sessionId': 'two'},
        {'enabled': false},
      ]);
      await subscription.cancel();
      await events.close();
      messenger.setMockMethodCallHandler(channel, null);
    },
  );
}
