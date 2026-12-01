// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/relay/http_relay_client.dart';
import 'package:peerlink/core/relay/storage_peer_relay_directory.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/identity_service.dart';
import 'package:peerlink/core/security/session_crypto.dart';
import 'package:peerlink/core/security/session_manager.dart';
import 'package:peerlink/core/security/signature_service.dart';
import 'package:peerlink/features/calls/application/call_notification_decline_service.dart';
import 'package:peerlink/features/calls/infrastructure/call_log_repository.dart';
import 'package:peerlink/features/calls/infrastructure/relay_call_notification_control_sender.dart';

/// One task owns an ephemeral signed-control sender. It never binds UI or
/// signaling and never restores/mutates the shared reliable messaging outbox.
class HeadlessCallNotificationActionComposition {
  HeadlessCallNotificationActionComposition({required StorageService storage})
    : _storage = storage;
  final StorageService _storage;
  RelayCallNotificationControlSender? _sender;
  late final service = CallNotificationDeclineService(
    repository: CallLogRepository(storage: _storage),
    sendControl: ({required peerId, required callId, required text}) async {
      _sender ??= await _createSender();
      await _sender!.send(peerId: peerId, callId: callId, text: text);
    },
  );
  Future<RelayCallNotificationControlSender> _createSender() async {
    await _storage.initLightweight();
    final identity = IdentityService(
      keyStore: SecureIdentityKeyStore(secrets: _storage.secretStore),
    );
    await identity.initialize();
    final messaging = ReliableMessagingService(
      HttpRelayClient(servers: const []),
      SessionManager(
        peerIdentityStore: SecurePeerIdentityStore(
          secrets: _storage.secretStore,
        ),
        identity: identity,
        crypto: SessionCrypto(),
        signatures: SignatureService(),
      ),
      identity.nodeId,
      enableEncryption: true,
      peerRelayDirectory: StoragePeerRelayDirectory(
        settings: _storage.getSettings(),
      ),
    );
    return Future<RelayCallNotificationControlSender>(() async {
      await messaging.initialize();
      messaging.configureRelayServers(
        (_storage.getSettings().get('relay_servers') as List? ?? const [])
            .whereType<String>()
            .toList(),
      );
      return RelayCallNotificationControlSender(messaging: messaging);
    }).onError((Object error, StackTrace stackTrace) async {
      await messaging.dispose();
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  Future<void> dispose() async {
    await _sender?.dispose();
  }
}
