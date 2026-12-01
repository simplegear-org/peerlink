import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/badges/app_badge_coordinator.dart';
import 'package:peerlink/app/calls/app_call_coordinator.dart';
import 'package:peerlink/core/calls/call_models.dart';
import 'package:peerlink/core/node/node_capability_apis.dart';
import 'package:peerlink/core/notification/app_badge_service.dart';
import 'package:peerlink/core/runtime/peer_access_control_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/calls/platform/ios_callkit_service.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/ui/state/calls_controller.dart';
import 'package:peerlink/ui/state/contacts_controller.dart';
import 'package:peerlink/ui/state/ui_app_controller.dart';

class _Calls extends Fake implements CallsApi {
  final events = StreamController<CallState>.broadcast();
  CallState state = CallState.idle;
  @override
  CallState get callState => state;
  @override
  Stream<CallState> get callStateStream => events.stream;
}

class _Callkit extends Fake implements IosCallkitService {
  final opens = StreamController<void>.broadcast();
  @override
  Stream<void> get onOpenCallScreen => opens.stream;
}

class _IconBadge extends AppBadgeService {
  _IconBadge({required super.storage});
  int total = 0;
  @override
  Future<int> syncFromUi({
    required int unreadMessages,
    required int missedCalls,
  }) async => total = unreadMessages + missedCalls;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'terminal runtime state reaches durable badge; call UI never marks history seen',
    () async {
      final root = await Directory.systemTemp.createTemp('missed-call-badge-');
      final storage = StorageService(rootDirectoryResolver: () async => root);
      await storage.init();
      final repository = CallLogRepository(storage: storage);
      final contacts = ContactsRepository(storage: storage);
      final contactsController = ContactsController(
        repository: contacts,
        accessControl: PeerAccessControlService(
          settingsBox: storage.getSettings(),
          contactsRepository: contacts,
        ),
      );
      final recorder = UiAppController(
        contactsRepository: contacts,
        callLogRepository: repository,
        contactsController: contactsController,
      );
      final icon = _IconBadge(storage: storage);
      final badge = AppBadgeCoordinator(
        appBadgeService: icon,
        callsController: CallsController(repository: repository),
        loadDurableUnreadMessagesCount: () async => 0,
      );
      final calls = _Calls()
        ..state = const CallState(
          phase: CallPhase.ended,
          callId: 'incoming',
          peerId: 'peer',
          direction: CallDirection.incoming,
          debugStatus: 'Пропущен',
        );
      final callkit = _Callkit();
      var refreshed = Completer<void>();
      final coordinator = AppCallCoordinator(
        calls: calls,
        canHandleExternalInteraction: () => true,
        recordCall: recorder.recordCall,
        syncCallRoute: (_) async {},
        showCallsTab: () {},
        onHistoryChanged: () {},
        showError: (_) {},
        refreshMissedCallsBadge: ({required markSeen}) async {
          await badge.refreshMissedCallsBadge(markSeen: markSeen);
          if (!refreshed.isCompleted) refreshed.complete();
        },
        iosCallkitService: callkit,
      );
      try {
        coordinator.start();
        await refreshed.future;
        expect(await repository.loadMissedCallsBadgeCount(), 1);
        expect(badge.missedCallsCountListenable.value, 1);
        expect(icon.total, 1);

        refreshed = Completer<void>();
        callkit.opens.add(null);
        await refreshed.future;
        expect(await repository.loadMissedCallsBadgeCount(), 1);
        expect(icon.total, 1);

        refreshed = Completer<void>();
        calls.events.add(
          CallState(
            phase: CallPhase.ended,
            callId: 'outgoing',
            peerId: 'peer',
            direction: CallDirection.outgoing,
            connectedAt: DateTime.now(),
            debugStatus: 'Завершен',
          ),
        );
        await refreshed.future;
        expect(await repository.loadMissedCallsBadgeCount(), 1);
        expect(icon.total, 1);

        await badge.refreshMissedCallsBadge(markSeen: true);
        expect(badge.missedCallsCountListenable.value, 0);
        expect(icon.total, 0);
        await StorageService.resetForTesting();
        final reopened = StorageService(
          rootDirectoryResolver: () async => root,
        );
        await reopened.initLightweight();
        expect(
          await CallLogRepository(
            storage: reopened,
          ).loadMissedCallsBadgeCount(),
          0,
        );
      } finally {
        await coordinator.dispose();
        await calls.events.close();
        await callkit.opens.close();
        await badge.dispose();
        contactsController.dispose();
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );
}
