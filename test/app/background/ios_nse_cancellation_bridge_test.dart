// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:ui';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/background/ios_nse_real_workload_entrypoint.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';

void main() {
  test('native codec cancellation reaches an active Dart execution', () async {
    final cancellation = InboundCancellation();
    final detach = bindNseCancellation(cancellation);
    final execution = InboundExecution(
      deadline: DateTime.now().add(const Duration(seconds: 10)),
      cancellation: cancellation,
    );
    final operation = Completer<void>();
    var ack = false;
    final active = execution.wait(() => operation.future).then((_) {
      execution.check(network: true);
      ack = true;
    });
    final stopped = expectLater(
      active,
      throwsA(
        isA<InboundStopped>().having(
          (value) => value.status,
          'status',
          InboundRunStatus.cancelled,
        ),
      ),
    );
    const codec = StandardMethodCodec();
    Future<ByteData?> send(String method) {
      final reply = Completer<ByteData?>();
      channelBuffers.push(
        'org.simplegear.peerlinkapp/nse_probe',
        codec.encodeMethodCall(MethodCall(method)),
        reply.complete,
      );
      return reply.future;
    }

    try {
      expect(await send('unknown'), isNull);
      expect(cancellation.isCancelled, isFalse);
      expect(codec.decodeEnvelope((await send('cancel'))!), isTrue);
      await stopped;
      operation.complete();
      await Future<void>.delayed(Duration.zero);
      expect(ack, isFalse, reason: 'Late work cannot authorize a new ACK');
      expect(codec.decodeEnvelope((await send('cancel'))!), isTrue);
    } finally {
      detach();
    }
  });
}
