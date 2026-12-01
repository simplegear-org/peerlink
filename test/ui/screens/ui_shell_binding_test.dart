import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/runtime/runtime_binding.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/ui/localization/app_strings.dart';
import 'package:peerlink/ui/screens/chat_screen.dart';
import 'package:peerlink/ui/screens/chat_screen_message_list.dart';
import 'package:peerlink/ui/screens/chats_screen.dart';
import 'package:peerlink/ui/screens/contacts_screen.dart';
import 'package:peerlink/ui/screens/calls_screen.dart';
import 'package:peerlink/ui/screens/settings_screen.dart';
import 'package:peerlink/ui/ui_app.dart';
import 'package:peerlink/ui/ui_shell.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/ui/widgets/message_bubble.dart';

import '../../app/runtime/runtime_binding_test.dart' show LocalGraphFixture;

Future<void> settleUi(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  late LocalGraphFixture fixture;
  late RuntimeBinding binding;
  late Directory logRoot;
  late AppFileLogger logger;
  var fixtureDisposed = false;

  setUp(() async {
    fixtureDisposed = false;
    fixture = LocalGraphFixture();
    await fixture.initialize();
    logRoot = await Directory.systemTemp.createTemp('ui-shell-logger-');
    logger = AppFileLogger.forTesting(logRoot, console: (_) {});
    await logger.initialize();
    binding = RuntimeBinding();
    await fixture.local.ui.chatController.createDirectChat(
      peerId: 'test-peer',
      name: 'Local chat',
    );
    await fixture.local.chatMessages.write('test-peer', [
      for (var i = 0; i < 40; i++)
        Message(
          id: 'msg-$i',
          peerId: 'test-peer',
          text: 'Local message $i',
          incoming: false,
          timestamp: DateTime(2026, 10, 4).add(Duration(minutes: i)),
        ).toJson(),
    ]);
    await fixture.local.ui.chatController.ensureChatLoaded('test-peer');
    for (final name in [
      'com.llfbandit.record/messages',
      'peerlink/deep_links/events',
      'peerlink/android_call_notifications/declines',
      'dev.fluttercommunity.plus/connectivity_status',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
  });
  tearDown(() async {
    binding.dispose();
    if (!fixtureDisposed) {
      await fixture.dispose();
      await logger.dispose();
    }
    await logRoot.delete(recursive: true);
  });

  Future<void> disposeFixture(WidgetTester tester) async {
    var complete = false;
    // Keep cleanup on the same scheduler as existing badge/stream futures.
    // SQLite worker and IOSink shutdown also need real IO turns. A wall-clock
    // polling budget is not a completion barrier, especially on a loaded CI host.
    final cleanup = fixture
        .dispose()
        .then((_) => logger.dispose())
        .whenComplete(() => complete = true);
    while (!complete) {
      // Yield one real event-loop turn, without a timed delay, then drain the
      // fake-clock continuations captured by the existing graph and log queue.
      await tester.runAsync(() => Future<void>(() {}));
      await tester.pump();
    }
    expect(complete, isTrue, reason: 'Local graph cleanup must complete');
    await cleanup;
    fixtureDisposed = true;
    expect(
      File('${logRoot.path}/logs/app-v2.log').lengthSync(),
      greaterThan(0),
    );
  }

  Widget app() => MaterialApp(
    locale: const Locale('ru'),
    supportedLocales: AppStrings.supportedLocales,
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    home: UiShell(base: fixture.base, local: fixture.local, runtime: binding),
  );

  testWidgets(
    'production tabs and selected tab survive runtime attachment',
    (tester) => logger.diagnostics.context().run(() async {
      try {
        await tester.pumpWidget(app());
        await tester.pump();
        expect(find.byType(ChatsScreen), findsOneWidget);
        expect(
          find.byType(ContactsScreen, skipOffstage: false),
          findsOneWidget,
        );
        expect(find.byType(CallsScreen, skipOffstage: false), findsOneWidget);
        expect(
          find.byType(SettingsScreen, skipOffstage: false),
          findsOneWidget,
        );
        final root = tester.state(find.byType(UiApp));
        await tester.tap(find.byIcon(Icons.people));
        await tester.pump();
        expect(
          tester
              .widget<NavigationBar>(find.byType(NavigationBar))
              .selectedIndex,
          0,
        );
        binding.bind(fixture.dependencies);
        await tester.pump();
        expect(identical(root, tester.state(find.byType(UiApp))), isTrue);
        expect(
          tester
              .widget<NavigationBar>(find.byType(NavigationBar))
              .selectedIndex,
          0,
        );
        // Durable badge reads use real storage IO; drain before graph teardown.
        await settleUi(tester);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await disposeFixture(tester);
      }
    }),
  );

  testWidgets(
    'offline chat, nested dialog, draft and controller remain after bind',
    (tester) => logger.diagnostics.context().run(() async {
      try {
        await tester.pumpWidget(app());
        await tester.pump();
        await tester.tap(find.text('test...peer'));
        await settleUi(tester);
        expect(find.byType(MessageBubble), findsWidgets);
        final screen = tester.widget<ChatScreen>(find.byType(ChatScreen));
        final state = tester.state(find.byType(ChatScreen));
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        final viewport = tester.widget<ChatScreenMessageList>(
          find.byType(ChatScreenMessageList),
        );
        expect(viewport.initialPositionApplied, isTrue);
        await tester.drag(
          find.byType(ChatScreenMessageList),
          const Offset(0, 250),
        );
        await settleUi(tester);
        final scrollOffset = viewport.scrollController.offset;
        await expectLater(
          binding.createAndBind(() async => throw StateError('network failed')),
          throwsStateError,
        );
        await tester.pump();
        expect(identical(state, tester.state(find.byType(ChatScreen))), isTrue);
        await tester.enterText(find.byType(TextField).last, 'offline draft');
        await tester.pump();
        showDialog<void>(
          context: tester.element(find.byType(ChatScreen)),
          builder: (_) => const AlertDialog(title: Text('Nested route')),
        );
        await settleUi(tester);
        binding.bind(fixture.dependencies);
        await tester.pump();
        expect(find.text('Nested route'), findsOneWidget);
        expect(
          identical(
            navigator,
            tester.state<NavigatorState>(find.byType(Navigator)),
          ),
          isTrue,
        );
        navigator.pop();
        await settleUi(tester);
        expect(identical(state, tester.state(find.byType(ChatScreen))), isTrue);
        final after = tester.widget<ChatScreen>(find.byType(ChatScreen));
        expect(identical(screen.chat, after.chat), isTrue);
        expect(identical(screen.controller, after.controller), isTrue);
        expect(find.text('offline draft'), findsOneWidget);
        expect(viewport.scrollController.offset, scrollOffset);
        navigator.pop();
        await settleUi(tester);
        await tester.tap(find.text('test...peer'));
        await settleUi(tester);
        expect(find.text('offline draft'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await disposeFixture(tester);
      }
    }),
  );
}
