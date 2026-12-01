import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/ui/widgets/unread_messages_navigation_destination.dart';

void main() {
  testWidgets('unread update rebuilds only the navigation destination', (
    tester,
  ) async {
    final unread = ValueNotifier<int>(0);
    var shellBuilds = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            shellBuilds++;
            return Scaffold(
              bottomNavigationBar: NavigationBar(
                destinations: [
                  UnreadMessagesNavigationDestination(
                    unreadMessagesCount: unread,
                    label: 'Chats',
                  ),
                  const NavigationDestination(
                    icon: Icon(Icons.settings),
                    label: 'Settings',
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );

    expect(shellBuilds, 1);
    expect(find.byType(Badge), findsNothing);

    unread.value = 3;
    await tester.pump();

    expect(shellBuilds, 1);
    expect(find.byType(Badge), findsOneWidget);
    expect(find.text('3'), findsOneWidget);

    unread.dispose();
  });
}
