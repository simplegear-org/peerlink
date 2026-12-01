import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/application/chat_controller_lifecycle_service.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';

class _Runtime extends Fake implements ChatRuntimeApi {
  int polls = 0;

  @override
  Future<int> pollRelay({List<String>? relayServers}) async {
    polls++;
    return 0;
  }
}

void main() {
  test('resume reconciles before polling relay', () async {
    final runtime = _Runtime();
    final release = Completer<void>();
    var reconciliations = 0;
    var badges = 0;
    final lifecycle = ChatControllerLifecycleService(
      facade: runtime,
      setPeerStatus: (_, _) {},
      syncBadgeCount: () => badges++,
      reconcileExternalSummaries: () async {
        reconciliations++;
        await release.future;
      },
      logQueue: (_) {},
      resumeRecoverableFileQueue: () {},
      resumePendingOutgoingRelayMedia: ({required reason}) async {},
      resumeInterruptedIncomingMediaQueue: ({required reason}) async {},
    );

    lifecycle.handleAppResumed();
    expect(reconciliations, 1);
    expect(runtime.polls, 0);
    expect(badges, 0);
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(runtime.polls, 1);
    expect(badges, 1);
  });
}
