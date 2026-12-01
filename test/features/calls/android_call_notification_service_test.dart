import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/calls/platform/android_call_notification_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('peerlink/android_call_notifications/methods');
  const window = MethodChannel('peerlink/android_call_window/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(window, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'reports lock-screen handoff and closure without logging the call ID',
    () async {
      const callId = 'private-window-call';
      final records = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: records.add,
        enabled: (_) => true,
      ).context();
      final calls = <String>[];
      messenger.setMockMethodCallHandler(window, (call) async {
        expect(call.arguments, callId);
        calls.add(call.method);
        return call.method == 'present';
      });

      const service = AndroidCallNotificationService();
      await context.run(() async {
        expect(await service.updateCallWindow(callId, visible: true), isTrue);
        expect(await service.updateCallWindow(callId, visible: false), isFalse);
      });

      expect(calls, ['present', 'close']);
      final log = records.join('\n');
      expect(log, contains('android_call_window_present'));
      expect(log, contains('android_call_window_close'));
      expect(log, contains('not_found'));
      expect(log, isNot(contains(callId)));
      expect(log, isNot(contains(context.operationId)));
    },
  );

  test(
    'native presentation receives the remaining invite window and reports permission',
    () async {
      final records = <String>[];
      final context = DiagnosticLogger(
        console: (_) {},
        file: records.add,
        enabled: (_) => true,
      ).context();
      final settingsCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        settingsCalls.add(call);
        return 'heads_up_only';
      });
      final callId = DateTime.now()
          .subtract(const Duration(seconds: 10))
          .microsecondsSinceEpoch
          .toString();
      await context.run(
        () => const AndroidCallNotificationService().showIncomingCall(
          peerId: 'private-peer',
          callId: callId,
          isVideo: false,
          callerName: 'private-caller',
        ),
      );
      final nativeCall = settingsCalls.single;
      expect(nativeCall.method, 'showIncomingCall');
      expect(
        nativeCall.arguments['ringingTimeoutMs'],
        inInclusiveRange(1, 20000),
      );
      final log = records.join('\n');
      expect(log, contains('CALL_NOTIFICATION_PRESENTATION'));
      expect(log, contains('permission_denied'));
      expect(log, contains(context.operationId));
      for (final value in ['private-peer', callId, 'private-caller']) {
        expect(log, isNot(contains(value)));
      }
    },
  );

  test(
    'foreground messaging runtime lease uses native ownership channel',
    () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'acquireForegroundMessagingRuntimeLease') {
          return true;
        }
        return null;
      });

      const service = AndroidCallNotificationService();
      expect(await service.acquireForegroundMessagingRuntimeLease(), isTrue);
      await service.releaseForegroundMessagingRuntimeLease();

      expect(calls, [
        'acquireForegroundMessagingRuntimeLease',
        'releaseForegroundMessagingRuntimeLease',
      ]);
    },
  );

  test(
    'foreground messaging runtime lease can be denied by active Job',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'acquireForegroundMessagingRuntimeLease') {
          return false;
        }
        return null;
      });

      const service = AndroidCallNotificationService();
      expect(await service.acquireForegroundMessagingRuntimeLease(), isFalse);
    },
  );
}
