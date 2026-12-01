// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../push/push_api_client.dart';
import '../security/identity_service.dart';
import '../../features/notifications/domain/notification_mute_state.dart';
import 'app_file_logger.dart';
import 'contacts_repository.dart';
import 'peer_access_control_service.dart';
import 'push_servers_service.dart';
import 'storage_service.dart';

class PushAccessPolicySyncService {
  static const _notificationMuteStorageKey = 'peerlink.notification_mute.v1';
  static const _lastSnapshotHashKey = 'push_access_policy_last_hash.v1';
  static const _policyVersionKey = 'push_access_policy_version.v1';
  static const _pendingSyncKey = 'push_access_policy_pending.v1';
  static const _pushServerUrlDefine = String.fromEnvironment('PUSH_SERVER_URL');
  static const _pushApiTokenDefine = String.fromEnvironment(
    'PUSH_API_TOKEN',
    defaultValue: 'peerlink',
  );

  final IdentityService identity;
  final StorageService storage;
  final PushApiClient pushApiClient;
  final List<Uri> Function()? resolvePushBaseUris;
  final DateTime Function() now;

  Future<void>? _syncFuture;

  PushAccessPolicySyncService({
    required this.identity,
    required this.storage,
    required this.pushApiClient,
    this.resolvePushBaseUris,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  ApplicationStateBox get _settings => storage.getSettings();

  Future<void> syncNow({required String reason, bool force = false}) async {
    while (true) {
      final current = _syncFuture;
      if (current != null) {
        try {
          await current;
        } catch (_) {
          if (!force) rethrow;
        }
        if (!force) {
          return;
        }
        continue;
      }
      final future = _syncNowImpl(reason: reason, force: force);
      _syncFuture = future;
      try {
        await future;
      } finally {
        if (identical(_syncFuture, future)) {
          _syncFuture = null;
        }
      }
      return;
    }
  }

  Future<void> retryPending({required String reason}) async {
    if (_settings.get(_pendingSyncKey) == true) {
      await syncNow(reason: reason, force: true);
    }
  }

  Future<void> _syncNowImpl({
    required String reason,
    required bool force,
  }) async {
    final endpoints = _activePushBaseUris();
    if (endpoints.isEmpty) {
      await _settings.put(_pendingSyncKey, true);
      _log('skip reason=$reason no_endpoint pending=true');
      return;
    }

    final snapshot = _buildSnapshot();
    final lastHash = _settings.get(_lastSnapshotHashKey) as String?;
    final pending = _settings.get(_pendingSyncKey) == true;
    if (!force && !pending && lastHash == snapshot.hash) {
      _log('skip reason=$reason unchanged endpoints=${endpoints.length}');
      return;
    }

    final version = lastHash == snapshot.hash
        ? _readPolicyVersion()
        : _readPolicyVersion() + 1;
    _log(
      'start reason=$reason force=$force pending=$pending '
      'version=$version endpoints=${endpoints.length} '
      'contacts=${snapshot.contactPeerIds.length} '
      'blocked=${snapshot.blockedPeerIds.length} '
      'mutedMessages=${snapshot.mutedMessagePeerIds.length + snapshot.mutedMessageGroupIds.length} '
      'mutedCalls=${snapshot.mutedCallPeerIds.length + snapshot.mutedCallGroupIds.length} '
      'hash=${snapshot.hash}',
    );
    final bearerToken = _pushBearerToken();
    var failed = 0;
    var acceptedVersion = version;
    for (final baseUri in endpoints) {
      try {
        acceptedVersion = await _syncEndpoint(
          baseUri: baseUri,
          snapshot: snapshot,
          initialVersion: acceptedVersion,
          bearerToken: bearerToken,
        );
      } catch (error, stackTrace) {
        failed += 1;
        _log(
          'endpoint failed reason=$reason uri=$baseUri error=$error',
          stackTrace: stackTrace,
        );
      }
    }

    if (failed > 0) {
      await _settings.put(_pendingSyncKey, true);
      _log(
        'failed reason=$reason failed=$failed endpoints=${endpoints.length}',
      );
      return;
    }
    await _settings.put(_lastSnapshotHashKey, snapshot.hash);
    await _settings.put(_policyVersionKey, acceptedVersion);
    await _settings.put(_pendingSyncKey, false);
    _log(
      'done reason=$reason version=$acceptedVersion '
      'endpoints=${endpoints.length}',
    );
  }

  Future<int> _syncEndpoint({
    required Uri baseUri,
    required _AccessPolicySnapshot snapshot,
    required int initialVersion,
    required String? bearerToken,
  }) async {
    var version = initialVersion;
    for (var attempt = 0; attempt < 2; attempt += 1) {
      final result = await pushApiClient.syncAccessPolicy(
        baseUri: baseUri,
        identity: identity,
        userId: identity.nodeId,
        allowMessagesOnlyFromContacts: snapshot.allowMessagesOnlyFromContacts,
        contactPeerIds: snapshot.contactPeerIds,
        blockedPeerIds: snapshot.blockedPeerIds,
        mutedMessagePeerIds: snapshot.mutedMessagePeerIds,
        mutedMessageGroupIds: snapshot.mutedMessageGroupIds,
        mutedCallPeerIds: snapshot.mutedCallPeerIds,
        mutedCallGroupIds: snapshot.mutedCallGroupIds,
        policyVersion: version,
        updatedAt: snapshot.updatedAt,
        snapshotHash: snapshot.hash,
        bearerToken: bearerToken,
      );
      if (!result.ok) {
        throw StateError('access policy sync failed');
      }
      if (!result.stale) {
        return version;
      }
      final serverVersion = result.policyVersion;
      if (serverVersion == null || serverVersion < version) {
        throw StateError('access policy stale response has invalid version');
      }
      if (result.snapshotHash == snapshot.hash) {
        _log(
          'stale uri=$baseUri serverVersion=$serverVersion '
          'snapshot=unchanged',
        );
        return serverVersion;
      }
      version = serverVersion + 1;
      _log(
        'stale uri=$baseUri serverVersion=$serverVersion '
        'retryVersion=$version',
      );
    }
    throw StateError('access policy sync stayed stale');
  }

  _AccessPolicySnapshot _buildSnapshot() {
    final accessControl = PeerAccessControlService(
      settingsBox: _settings,
      contactsRepository: ContactsRepository(storage: storage),
    );
    final contacts =
        ContactsRepository(storage: storage)
            .loadAll()
            .map((contact) => contact.peerId.trim())
            .where((peerId) => peerId.isNotEmpty && peerId.length <= 128)
            .toSet()
            .toList(growable: false)
          ..sort();
    final blocked =
        accessControl
            .blockedPeers()
            .map((peer) => peer.peerId.trim())
            .where((peerId) => peerId.isNotEmpty && peerId.length <= 128)
            .toSet()
            .toList(growable: false)
          ..sort();
    final updatedAt = _serverCompatibleIso8601(now());
    final muteState = NotificationMuteState.fromJson(
      _settings.get(_notificationMuteStorageKey),
    );
    final mutedMessagePeerIds = _sortedMuteIds(
      muteState.mutedIdsFor(NotificationMuteChannel.directMessage),
    );
    final mutedMessageGroupIds = _sortedMuteIds(
      muteState.mutedIdsFor(NotificationMuteChannel.groupMessage),
    );
    final mutedCallPeerIds = _sortedMuteIds(
      muteState.mutedIdsFor(NotificationMuteChannel.directCall),
    );
    final mutedCallGroupIds = _sortedMuteIds(
      muteState.mutedIdsFor(NotificationMuteChannel.groupCall),
    );
    final body = <String, dynamic>{
      'userId': identity.nodeId,
      'allowMessagesOnlyFromContacts':
          accessControl.allowMessagesOnlyFromContacts,
      'contactPeerIds': contacts,
      'blockedPeerIds': blocked,
      'mutedMessagePeerIds': mutedMessagePeerIds,
      'mutedMessageGroupIds': mutedMessageGroupIds,
      'mutedCallPeerIds': mutedCallPeerIds,
      'mutedCallGroupIds': mutedCallGroupIds,
    };
    return _AccessPolicySnapshot(
      allowMessagesOnlyFromContacts:
          accessControl.allowMessagesOnlyFromContacts,
      contactPeerIds: contacts,
      blockedPeerIds: blocked,
      mutedMessagePeerIds: mutedMessagePeerIds,
      mutedMessageGroupIds: mutedMessageGroupIds,
      mutedCallPeerIds: mutedCallPeerIds,
      mutedCallGroupIds: mutedCallGroupIds,
      updatedAt: updatedAt,
      hash: sha256.convert(utf8.encode(jsonEncode(body))).toString(),
    );
  }

  List<Uri> _activePushBaseUris() {
    final resolved = resolvePushBaseUris?.call();
    if (resolved != null) {
      final result = <String, Uri>{};
      for (final uri in resolved) {
        if (uri.hasScheme && uri.host.isNotEmpty) {
          result.putIfAbsent(uri.toString(), () => uri);
        }
      }
      if (result.isNotEmpty) {
        return result.values.toList(growable: false);
      }
    }

    final result = <String, Uri>{};
    final envPushUrl = _pushServerUrlDefine.trim();
    if (envPushUrl.isNotEmpty) {
      final parsed = Uri.tryParse(envPushUrl);
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        result.putIfAbsent(parsed.toString(), () => parsed);
      }
    }
    for (final endpoint in PushServersService.extractActiveEndpointsFromStorage(
      _settings.get('push_servers'),
    )) {
      final parsed = Uri.tryParse(endpoint);
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        result.putIfAbsent(parsed.toString(), () => parsed);
      }
    }
    final legacy = _settings.get('push_server_url');
    if (legacy is String) {
      final parsed = Uri.tryParse(legacy.trim());
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        result.putIfAbsent(parsed.toString(), () => parsed);
      }
    }
    return result.values.toList(growable: false);
  }

  int _readPolicyVersion() {
    final raw = _settings.get(_policyVersionKey);
    if (raw is int) {
      return raw;
    }
    if (raw is String) {
      return int.tryParse(raw) ?? 0;
    }
    return 0;
  }

  String? _pushBearerToken() {
    final token = _pushApiTokenDefine.trim();
    return token.isEmpty ? null : token;
  }

  List<String> _sortedMuteIds(Iterable<String> ids) =>
      ids
          .map((id) => id.trim())
          .where((id) => id.isNotEmpty && id.length <= 128)
          .toSet()
          .toList(growable: false)
        ..sort();

  void _log(String message, {StackTrace? stackTrace}) {
    AppFileLogger.log('[push_access_policy] $message', stackTrace: stackTrace);
  }

  String _serverCompatibleIso8601(DateTime value) {
    final utc = value.toUtc();
    return DateTime.fromMillisecondsSinceEpoch(
      utc.millisecondsSinceEpoch,
      isUtc: true,
    ).toIso8601String();
  }
}

class _AccessPolicySnapshot {
  final bool allowMessagesOnlyFromContacts;
  final List<String> contactPeerIds;
  final List<String> blockedPeerIds;
  final List<String> mutedMessagePeerIds;
  final List<String> mutedMessageGroupIds;
  final List<String> mutedCallPeerIds;
  final List<String> mutedCallGroupIds;
  final String updatedAt;
  final String hash;

  const _AccessPolicySnapshot({
    required this.allowMessagesOnlyFromContacts,
    required this.contactPeerIds,
    required this.blockedPeerIds,
    required this.mutedMessagePeerIds,
    required this.mutedMessageGroupIds,
    required this.mutedCallPeerIds,
    required this.mutedCallGroupIds,
    required this.updatedAt,
    required this.hash,
  });
}
