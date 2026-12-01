// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/relay/relay_models.dart';

import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/features/contacts/application/contact_profile_api.dart';
import 'package:peerlink/features/profile/application/profile_avatar_inbound_handler.dart';
import 'package:peerlink/features/profile/application/profile_transport.dart';

class AvatarService implements ProfileAvatarInboundHandler {
  static const String _settingsKey = 'peer_avatars_v1';
  static const String _localAvatarPathKey = 'local_avatar_path_v1';
  static const String _localAvatarUpdatedAtKey =
      'local_avatar_updated_at_ms_v1';
  static const String _localAvatarRevisionKey = 'local_avatar_revision_v1';
  static const String _localAvatarBytesB64Key = 'local_avatar_bytes_b64_v1';
  static const String _localAvatarMimeTypeKey = 'local_avatar_mime_type_v1';
  static const int _maxAvatarBytes = 1024 * 1024;

  final ProfileTransport transport;
  final StorageService storage;
  final ChatSummaryStore chatSummaryStore;
  final ContactProfileApi contacts;
  final Future<String?> Function(String peerId) restoreCachedAvatar;
  final StreamController<String> _updatesController =
      StreamController<String>.broadcast();
  Future<void> _mutation = Future<void>.value();
  bool _disposed = false;
  int _pendingMutations = 0;
  final Map<String, _AvatarRecord> _peerAvatars = <String, _AvatarRecord>{};

  AvatarService({
    required this.transport,
    required this.storage,
    required this.chatSummaryStore,
    required this.contacts,
    required this.restoreCachedAvatar,
    bool bootstrapSync = true,
  }) {
    _loadFromStorage();
    if (bootstrapSync) {
      unawaited(
        _bootstrapSync().catchError((Object error) {
          AppFileLogger.log('[profile] avatar bootstrap failed');
        }),
      );
    }
  }

  Future<void> _serialize(Future<void> Function() action) {
    if (_disposed) return Future.error(StateError('Avatar owner disposed'));
    if (_pendingMutations >= 32) {
      return Future.error(StateError('Avatar mutation queue limit reached'));
    }
    _pendingMutations++;
    final next = _mutation.then((_) => action()).whenComplete(() {
      _pendingMutations--;
    });
    _mutation = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppFileLogger.log('[profile] avatar mutation failed');
      },
    );
    return next;
  }

  Future<void> setLocalAvatar(
    Uint8List bytes, {
    String mimeType = 'image/png',
  }) {
    if (bytes.length > _maxAvatarBytes) {
      return Future.error(StateError('Avatar image is too large'));
    }
    return _serialize(() => _setLocalAvatar(bytes, mimeType: mimeType));
  }

  Future<void> clearLocalAvatar() => _serialize(_clearLocalAvatar);
  @override
  Future<void> handleIncomingAvatarAnnouncement(
    String sender,
    String payload,
  ) => _serialize(() => _handleIncomingAvatarAnnouncement(sender, payload));
  @override
  Future<void> handleIncomingAvatarRemoval(String sender, String payload) =>
      _serialize(() => _handleIncomingAvatarRemoval(sender, payload));

  Stream<String> get updatesStream => _updatesController.stream;

  String? avatarPathForPeer(String peerId) {
    final path = _peerAvatars[peerId]?.path.trim();
    return path?.isNotEmpty == true ? path : null;
  }

  List<String> activeManagedAvatarPaths() {
    return _peerAvatars.values
        .map((entry) => entry.path.trim())
        .where((path) => path.isNotEmpty && storage.isManagedMediaPath(path))
        .toList(growable: false);
  }

  Future<void> clearAllAvatarMedia() => _serialize(_clearAllAvatarMedia);

  Future<void> _clearAllAvatarMedia() async {
    final settings = storage.getSettings();
    final entries = List<MapEntry<String, _AvatarRecord>>.from(
      _peerAvatars.entries,
    );
    await settings.updateAll((box) {
      for (final key in [
        _localAvatarPathKey,
        _localAvatarUpdatedAtKey,
        _localAvatarRevisionKey,
        _localAvatarBytesB64Key,
        _localAvatarMimeTypeKey,
        _settingsKey,
      ]) {
        box.remove(key);
      }
    });
    _peerAvatars.clear();
    for (final entry in entries) {
      if (storage.isManagedMediaPath(entry.value.path)) {
        await _retireAvatar(entry.key, entry.value);
      }
    }
    _updatesController.add(transport.peerId);
  }

  String? get localAvatarPath => avatarPathForPeer(transport.peerId);

  Future<void> _setLocalAvatar(
    Uint8List bytes, {
    String mimeType = 'image/png',
  }) async {
    if (bytes.isEmpty) {
      return;
    }
    if (bytes.length > _maxAvatarBytes) {
      throw StateError('Avatar image is too large (${bytes.length} bytes)');
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final previousRecord = _peerAvatars[transport.peerId];
    final previousVersion = previousRecord?.updatedAtMs ?? 0;
    final previousRevision = previousRecord?.revision ?? 0;
    final updatedAtMs = now > previousVersion ? now : previousVersion + 1;
    final avatarRevision = previousRevision + 1;
    final path = await storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: '${transport.peerId}_$updatedAtMs',
      fileName: 'avatar_${_safeMimeExt(mimeType)}',
      bytes: bytes,
    );
    if (path.isEmpty) {
      throw StateError('Failed to save avatar image');
    }

    await _commitAvatar(
      transport.peerId,
      _AvatarRecord(
        path: path,
        updatedAtMs: updatedAtMs,
        revision: avatarRevision,
        mimeType: mimeType,
      ),
    );
    _updatesController.add(transport.peerId);

    await broadcastLocalAvatarToKnownPeers(
      mimeType: mimeType,
      bytes: bytes,
      updatedAtMs: updatedAtMs,
      avatarRevision: avatarRevision,
    );
  }

  Future<void> _clearLocalAvatar() async {
    final current = _peerAvatars[transport.peerId];
    if (current == null) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final updatedAtMs = now > current.updatedAtMs
        ? now
        : current.updatedAtMs + 1;
    final avatarRevision = current.revision + 1;
    await _commitAvatar(
      transport.peerId,
      _AvatarRecord(
        path: '',
        updatedAtMs: updatedAtMs,
        revision: avatarRevision,
        mimeType: current.mimeType,
      ),
    );
    _updatesController.add(transport.peerId);
    await _broadcastLocalAvatarRemoval(
      updatedAtMs: updatedAtMs,
      avatarRevision: avatarRevision,
    );
  }

  Future<void> broadcastLocalAvatarToKnownPeers({
    required String mimeType,
    required Uint8List bytes,
    required int updatedAtMs,
    required int avatarRevision,
  }) async {
    final recipients = await _knownPeerIds();
    await _announceLocalAvatarToRecipients(
      recipients: recipients,
      bytes: bytes,
      mimeType: mimeType,
      updatedAtMs: updatedAtMs,
      avatarRevision: avatarRevision,
    );
  }

  /// Best-effort profile sync for a newly established direct relationship.
  Future<void> sendLocalAvatarToPeer(String peerId) async {
    final recipient = peerId.trim();
    if (recipient.isEmpty || recipient == transport.peerId) return;
    final local = _peerAvatars[transport.peerId];
    final avatarBytes = await _readLocalAvatarBytes();
    final mimeType =
        (storage.getSettings().get(_localAvatarMimeTypeKey) as String?) ??
        'image/png';
    if (local == null || avatarBytes == null) return;
    try {
      final bytes = avatarBytes;
      if (bytes.isEmpty || bytes.length > _maxAvatarBytes) return;
      await _announceLocalAvatarToRecipients(
        recipients: <String>[recipient],
        bytes: bytes,
        mimeType: mimeType,
        updatedAtMs: local.updatedAtMs,
        avatarRevision: local.revision,
      );
    } catch (_) {
      // Profile sync remains best effort.
    }
  }

  Future<void> _handleIncomingAvatarAnnouncement(
    String senderPeerId,
    String payloadRaw,
  ) async {
    final sender = senderPeerId.trim();
    if (sender.isEmpty) {
      return;
    }

    Map<String, dynamic> payload;
    try {
      final decoded = jsonDecode(payloadRaw);
      if (decoded is! Map) {
        return;
      }
      payload = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }

    final blobId = (payload['blobId'] as String? ?? '').trim();
    final mimeType = (payload['mimeType'] as String? ?? 'image/png').trim();
    final updatedAtMs = payload['updatedAtMs'] is int
        ? payload['updatedAtMs'] as int
        : int.tryParse('${payload['updatedAtMs']}') ?? 0;
    final rawRevision = payload['avatarRevision'];
    final avatarRevision = rawRevision is int
        ? rawRevision
        : int.tryParse('${rawRevision ?? ''}') ?? 0;
    if (blobId.isEmpty || updatedAtMs <= 0) {
      return;
    }

    final current = _peerAvatars[sender];
    final currentRevision = current?.revision ?? 0;
    if (avatarRevision > 0) {
      if (avatarRevision <= currentRevision) {
        return;
      }
    } else if (current != null && current.updatedAtMs >= updatedAtMs) {
      return;
    }

    late final RelayBlobDownload blob;
    try {
      blob = await transport.downloadBlob(blobId);
    } catch (_) {
      AppFileLogger.log('[profile] avatar download failed');
      return;
    }
    if (blob.isNotFound) {
      return;
    }
    if (blob.payload.isEmpty || blob.payload.length > _maxAvatarBytes) {
      return;
    }
    final filePath = await storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: '${sender}_$updatedAtMs',
      fileName: 'avatar_$sender.${_safeMimeExt(mimeType)}',
      bytes: blob.payload,
    );
    if (filePath.isEmpty) {
      return;
    }

    await _commitAvatar(
      sender,
      _AvatarRecord(
        path: filePath,
        updatedAtMs: updatedAtMs,
        revision: avatarRevision > 0
            ? avatarRevision
            : (currentRevision == 0 ? 1 : currentRevision),
        mimeType: mimeType,
      ),
    );
    _updatesController.add(sender);
  }

  Future<void> _handleIncomingAvatarRemoval(
    String senderPeerId,
    String payloadRaw,
  ) async {
    final sender = senderPeerId.trim();
    if (sender.isEmpty) {
      return;
    }
    Map<String, dynamic> payload;
    try {
      final decoded = jsonDecode(payloadRaw);
      if (decoded is! Map) {
        return;
      }
      payload = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    final updatedAtMs = payload['updatedAtMs'] is int
        ? payload['updatedAtMs'] as int
        : int.tryParse('${payload['updatedAtMs']}') ?? 0;
    final rawRevision = payload['avatarRevision'];
    final avatarRevision = rawRevision is int
        ? rawRevision
        : int.tryParse('${rawRevision ?? ''}') ?? 0;
    if (updatedAtMs <= 0) {
      return;
    }
    final current = _peerAvatars[sender];
    final currentRevision = current?.revision ?? 0;
    if (avatarRevision > 0) {
      if (avatarRevision <= currentRevision) {
        return;
      }
    } else {
      if (current == null || current.updatedAtMs > updatedAtMs) {
        return;
      }
    }
    await _commitAvatar(
      sender,
      _AvatarRecord(
        path: '',
        updatedAtMs: updatedAtMs,
        revision: avatarRevision > 0
            ? avatarRevision
            : (currentRevision == 0 ? 1 : currentRevision),
        mimeType: current?.mimeType,
      ),
    );
    _updatesController.add(sender);
  }

  @override
  Future<void> handleIncomingAvatarQuery(
    String senderPeerId,
    String payloadRaw,
  ) async {
    final sender = senderPeerId.trim();
    if (sender.isEmpty || sender == transport.peerId) {
      return;
    }
    try {
      final decoded = jsonDecode(payloadRaw);
      if (decoded is! Map) {
        return;
      }
    } catch (_) {
      return;
    }

    final local = _peerAvatars[transport.peerId];
    if (local == null) {
      return;
    }
    final settings = storage.getSettings();
    final bytes = await _readLocalAvatarBytes();
    if (bytes == null) return;
    final mimeType =
        (settings.get(_localAvatarMimeTypeKey) as String?) ?? 'image/png';
    await _announceLocalAvatarToRecipients(
      recipients: <String>[sender],
      bytes: bytes,
      mimeType: mimeType,
      updatedAtMs: local.updatedAtMs,
      avatarRevision: local.revision,
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    await _mutation;
    await _updatesController.close();
  }

  Future<List<String>> _knownPeerIds() async {
    final peers = <String>{};
    final contactKeys = List<Object?>.from(storage.getContacts().keys);

    for (final key in contactKeys) {
      final normalized = '$key'.trim();
      if (normalized.isNotEmpty) {
        peers.add(normalized);
      }
    }

    final summaries = await chatSummaryStore.loadAll();
    for (final raw in summaries) {
      final peerId = (raw['peerId'] as String? ?? '').trim();
      final isGroup = raw['isGroup'] == true || peerId.startsWith('group:');
      if (peerId.isNotEmpty && !isGroup && peerId != transport.peerId) {
        peers.add(peerId);
      }
      final rawMembers = raw['memberPeerIds'];
      if (rawMembers is List) {
        for (final item in rawMembers) {
          if (item is String &&
              item.trim().isNotEmpty &&
              item.trim() != transport.peerId) {
            peers.add(item.trim());
          }
        }
      }
    }

    peers.remove(transport.peerId);
    return peers.toList(growable: false);
  }

  Future<void> _broadcastLocalAvatarRemoval({
    required int updatedAtMs,
    required int avatarRevision,
  }) async {
    final payload = jsonEncode(<String, dynamic>{
      'type': 'avatar_remove',
      'v': 2,
      'updatedAtMs': updatedAtMs,
      'avatarRevision': avatarRevision,
    });
    final recipients = await _knownPeerIds();
    for (final peerId in recipients) {
      try {
        await transport.sendControlMessage(
          peerId,
          kind: 'profileAvatarRemove',
          text: payload,
        );
      } catch (_) {
        // best effort
      }
    }
  }

  Future<void> restoreLocalCache() => _serialize(_restoreLocalCache);

  Future<void> _restoreLocalCache() async {
    await _recoverLocalAvatarFromEmbedded();
    await _recoverPeerAvatarsFromEmbedded();
  }

  Future<void> _retireAvatar(String peerId, _AvatarRecord record) async {
    try {
      await storage.deleteMediaFile(
        record.path,
        peerId: '_avatars',
        messageId: '${peerId}_${record.updatedAtMs}',
      );
    } catch (_) {
      AppFileLogger.log('[profile] obsolete avatar cleanup failed');
    }
  }

  Future<Uint8List?> _readLocalAvatarBytes() async {
    final local = _peerAvatars[transport.peerId];
    if (local == null) return null;
    try {
      final lease = await storage.acquireMedia(local.path);
      if (lease == null) return null;
      try {
        final file = File(lease.path);
        if (await file.length() > _maxAvatarBytes) return null;
        final bytes = await file.readAsBytes();
        return bytes.isEmpty ? null : bytes;
      } finally {
        await lease.release();
      }
    } catch (_) {
      AppFileLogger.log('[profile] local avatar access failed');
      return null;
    } // Profile announcement remains best effort.
  }

  Future<void> _bootstrapSync() async {
    await restoreLocalCache();
    await _requestMissingPeerAvatars();
  }

  Future<void> attachNetwork() => _requestMissingPeerAvatars();

  Future<void> _recoverLocalAvatarFromEmbedded() async {
    final local = _peerAvatars[transport.peerId];
    if (local != null &&
        local.path.isNotEmpty &&
        File(local.path).existsSync()) {
      return;
    }

    final settings = storage.getSettings();
    final encoded = settings.get(_localAvatarBytesB64Key) as String?;
    if (encoded == null || encoded.isEmpty) {
      return;
    }
    Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } catch (_) {
      return;
    }
    if (bytes.isEmpty || bytes.length > _maxAvatarBytes) {
      return;
    }
    final mimeType =
        (settings.get(_localAvatarMimeTypeKey) as String?) ?? 'image/png';
    final updatedRaw = settings.get(_localAvatarUpdatedAtKey);
    final updatedAtMs = updatedRaw is int
        ? updatedRaw
        : int.tryParse('${updatedRaw ?? 0}') ??
              DateTime.now().millisecondsSinceEpoch;
    final revisionRaw = settings.get(_localAvatarRevisionKey);
    final revision = revisionRaw is int
        ? revisionRaw
        : int.tryParse('${revisionRaw ?? ''}') ?? 1;
    final path = await storage.saveMediaBytes(
      peerId: '_avatars',
      messageId: '${transport.peerId}_$updatedAtMs',
      fileName: 'avatar_${_safeMimeExt(mimeType)}',
      bytes: bytes,
    );
    if (path.isEmpty) {
      return;
    }
    await _commitAvatar(
      transport.peerId,
      _AvatarRecord(
        path: path,
        updatedAtMs: updatedAtMs,
        revision: revision,
        mimeType: mimeType,
      ),
    );
    _updatesController.add(transport.peerId);
  }

  Future<void> _recoverPeerAvatarsFromEmbedded() async {
    final peerIds = List<String>.from(_peerAvatars.keys);
    final restoredPeerIds = <String>[];
    for (final peerId in peerIds) {
      if (peerId == transport.peerId) {
        continue;
      }
      final record = _peerAvatars[peerId];
      if (record == null) {
        continue;
      }
      final restoredPath = await restoreCachedAvatar(peerId);
      if (restoredPath != null) {
        _peerAvatars[peerId] = record.copyWith(path: restoredPath);
        restoredPeerIds.add(peerId);
        continue;
      }
    }
    await _persist();
    for (final peerId in restoredPeerIds) {
      _updatesController.add(peerId);
    }
  }

  Future<void> _requestMissingPeerAvatars() async {
    final payload = jsonEncode(<String, dynamic>{
      'type': 'avatar_query',
      'v': 1,
      'requestedAtMs': DateTime.now().millisecondsSinceEpoch,
    });
    final peers = await _knownPeerIds();
    for (final peerId in peers) {
      final record = _peerAvatars[peerId];
      if (record != null &&
          record.path.isNotEmpty &&
          File(record.path).existsSync()) {
        continue;
      }
      try {
        await transport.sendControlMessage(
          peerId,
          kind: 'profileAvatarQuery',
          text: payload,
        );
      } catch (_) {
        // Best effort.
      }
    }
  }

  Future<void> _announceLocalAvatarToRecipients({
    required List<String> recipients,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
    required int avatarRevision,
  }) async {
    if (recipients.isEmpty) {
      return;
    }
    String blobId;
    try {
      blobId = await transport.uploadBlob(
        scopeKind: RelayBlobScopeKind.group,
        targetId: 'profile:${transport.peerId}',
        fileName:
            'avatar_${transport.peerId}_$updatedAtMs.${_safeMimeExt(mimeType)}',
        mimeType: mimeType,
        bytes: bytes,
        blobId: 'avatar:${transport.peerId}:$updatedAtMs',
      );
    } catch (_) {
      // Avatar announcements are best effort; a relay auth/config problem must
      // not interrupt app startup or chat initialization.
      return;
    }

    final payload = jsonEncode(<String, dynamic>{
      'type': 'avatar_announce',
      'v': 2,
      'blobId': blobId,
      'mimeType': mimeType,
      'updatedAtMs': updatedAtMs,
      'avatarRevision': avatarRevision,
      'sizeBytes': bytes.length,
    });

    for (final peerId in recipients) {
      try {
        await transport.sendControlMessage(
          peerId,
          kind: 'profileAvatar',
          text: payload,
        );
      } catch (_) {
        // Best effort; relay will deliver when peer is online.
      }
    }
  }

  void _loadFromStorage() {
    final settings = storage.getSettings();
    final localPath = storage.mediaPaths.resolve(
      settings.get(_localAvatarPathKey) as String?,
    );
    final localUpdated = settings.get(_localAvatarUpdatedAtKey);
    final localUpdatedAtMs = localUpdated is int
        ? localUpdated
        : int.tryParse('${localUpdated ?? 0}') ?? 0;
    final localRevisionRaw = settings.get(_localAvatarRevisionKey);
    final localRevision = localRevisionRaw is int
        ? localRevisionRaw
        : int.tryParse('${localRevisionRaw ?? ''}') ?? 0;
    final hasLocalFile =
        localPath != null &&
        localPath.isNotEmpty &&
        File(localPath).existsSync();
    if (hasLocalFile || localRevision > 0) {
      _peerAvatars[transport.peerId] = _AvatarRecord(
        path: hasLocalFile ? localPath : '',
        updatedAtMs: localUpdatedAtMs,
        revision: localRevision > 0 ? localRevision : 1,
      );
    }

    final raw = settings.get(_settingsKey);
    if (raw is! Map) {
      return;
    }
    for (final entry in raw.entries) {
      final peerId = '${entry.key}'.trim();
      if (peerId.isEmpty) {
        continue;
      }
      final value = entry.value;
      if (value is! Map) {
        continue;
      }
      final map = Map<String, dynamic>.from(value);
      final path =
          storage.mediaPaths.resolve(map['path'] as String?)?.trim() ?? '';
      final updatedRaw = map['updatedAtMs'];
      final updatedAtMs = updatedRaw is int
          ? updatedRaw
          : int.tryParse('${updatedRaw ?? 0}') ?? 0;
      final revisionRaw = map['revision'];
      final revision = revisionRaw is int
          ? revisionRaw
          : int.tryParse('${revisionRaw ?? ''}') ?? 0;
      final mimeType = (map['mimeType'] as String?)?.trim();
      final embeddedBytesBase64 = (map['embeddedBytesBase64'] as String?)
          ?.trim();
      final hasFile = path.isNotEmpty && File(path).existsSync();
      final hasEmbedded =
          embeddedBytesBase64 != null && embeddedBytesBase64.isNotEmpty;
      if (!hasFile && !hasEmbedded && revision <= 0) {
        continue;
      }
      _peerAvatars[peerId] = _AvatarRecord(
        path: hasFile ? path : '',
        updatedAtMs: updatedAtMs,
        revision: revision > 0 ? revision : 1,
        mimeType: mimeType,
        embeddedBytesBase64: embeddedBytesBase64,
      );
    }
  }

  Future<void> _persist({Map<String, _AvatarRecord>? records}) async {
    final avatars = records ?? _peerAvatars;
    final local = avatars[transport.peerId];
    final map = <String, dynamic>{};
    for (final entry in avatars.entries) {
      if (entry.key == transport.peerId) continue;
      map[entry.key] = <String, dynamic>{
        'path': storage.mediaPaths.encode(entry.value.path),
        'updatedAtMs': entry.value.updatedAtMs,
        'revision': entry.value.revision,
        'mimeType': entry.value.mimeType,
        // Retain migration evidence until a usable canonical object exists.
        if (entry.value.path.isEmpty && entry.value.embeddedBytesBase64 != null)
          'embeddedBytesBase64': entry.value.embeddedBytesBase64,
      };
    }
    await storage.getSettings().updateAll((box) {
      if (local == null) {
        box.remove(_localAvatarPathKey);
        box.remove(_localAvatarUpdatedAtKey);
        box.remove(_localAvatarMimeTypeKey);
        box.remove(_localAvatarBytesB64Key);
      } else {
        if (local.path.isEmpty) {
          box.remove(_localAvatarPathKey);
        } else {
          box[_localAvatarPathKey] = storage.mediaPaths.encode(local.path);
        }
        box[_localAvatarUpdatedAtKey] = local.updatedAtMs;
        box[_localAvatarRevisionKey] = local.revision;
        if (local.mimeType != null) {
          box[_localAvatarMimeTypeKey] = local.mimeType;
        }
        if (local.path.isNotEmpty) box.remove(_localAvatarBytesB64Key);
      }
      box[_settingsKey] = map;
    });
  }

  Future<void> _commitAvatar(String peerId, _AvatarRecord? next) async {
    final previous = _peerAvatars[peerId];
    final records = Map<String, _AvatarRecord>.from(_peerAvatars);
    if (next == null) {
      records.remove(peerId);
    } else {
      records[peerId] = next;
    }
    try {
      await _persist(records: records);
    } catch (_) {
      if (next != null) await _retireAvatar(peerId, next);
      rethrow;
    }
    if (next == null) {
      _peerAvatars.remove(peerId);
    } else {
      _peerAvatars[peerId] = next;
    }
    if (next != null) await _retireAvatar(peerId, next);
    if (previous != null) await _retireAvatar(peerId, previous);
  }

  String _safeMimeExt(String mimeType) {
    final normalized = mimeType.toLowerCase();
    if (normalized.contains('png')) {
      return 'png';
    }
    if (normalized.contains('jpeg') || normalized.contains('jpg')) {
      return 'jpg';
    }
    if (normalized.contains('webp')) {
      return 'webp';
    }
    return 'img';
  }
}

class _AvatarRecord {
  final String path;
  final int updatedAtMs;
  final int revision;
  final String? mimeType;
  final String? embeddedBytesBase64;

  const _AvatarRecord({
    required this.path,
    required this.updatedAtMs,
    required this.revision,
    this.mimeType,
    this.embeddedBytesBase64,
  });

  _AvatarRecord copyWith({
    String? path,
    int? updatedAtMs,
    int? revision,
    String? mimeType,
    String? embeddedBytesBase64,
  }) {
    return _AvatarRecord(
      path: path ?? this.path,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      revision: revision ?? this.revision,
      mimeType: mimeType ?? this.mimeType,
      embeddedBytesBase64: embeddedBytesBase64 ?? this.embeddedBytesBase64,
    );
  }
}
