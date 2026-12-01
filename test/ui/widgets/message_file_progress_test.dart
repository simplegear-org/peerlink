import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/ui/widgets/message_bubble_progress.dart';

void main() {
  testWidgets(
    'deferred media invites a tap without a busy indicator or stale percent',
    (tester) async {
      final message = Message(
        id: 'm',
        peerId: 'p',
        text: '',
        incoming: true,
        timestamp: DateTime.now(),
        kind: MessageKind.file,
        transferStatus: RelayTransferStatus.incomingDeferred,
        sendProgress: 0.9,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: MessageFileProgress(message: message)),
        ),
      );
      expect(find.text('Нажмите, чтобы скачать'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.textContaining('90%'), findsNothing);
      message.transferStatus = RelayTransferStatus.incomingDownloading;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: MessageFileProgress(message: message)),
        ),
      );
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    },
  );
}
