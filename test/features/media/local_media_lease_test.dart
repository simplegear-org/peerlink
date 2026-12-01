import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/media/application/local_media_access.dart';

void main() {
  test(
    'release retries failed cleanup and coalesces concurrent calls',
    () async {
      var attempts = 0;
      final gate = Completer<void>();
      final lease = LocalMediaLease('owned', () async {
        attempts++;
        if (attempts == 1) throw StateError('synthetic unlink failure');
        await gate.future;
      });
      await expectLater(lease.release(), throwsStateError);
      final retry = lease.release();
      final concurrent = lease.release();
      expect(attempts, 2);
      gate.complete();
      await Future.wait([retry, concurrent]);
      await lease.release();
      expect(attempts, 2);
    },
  );
}
