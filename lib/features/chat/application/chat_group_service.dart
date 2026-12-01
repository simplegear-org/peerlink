// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:peerlink/core/runtime/diagnostic_log.dart' as developer;
import 'dart:typed_data';

import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';

import 'package:peerlink/core/messaging/reliable_messaging_service.dart';
import 'package:peerlink/core/security/group_key_delivery.dart';
import 'package:peerlink/features/chat/application/chat_runtime_api.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/application/chat_group_flow_service.dart';

enum _ParticipantChange { add, remove }

class ChatGroupService {
  final ChatRuntimeApi facade;
  final StorageService storage;
  final ChatGroupFlowService groupFlowService;
  final Map<String, Future<Chat>> _groupCreateInFlight =
      <String, Future<Chat>>{};
  final Map<String, Future<void>> _groupControlDispatches =
      <String, Future<void>>{};

  ChatGroupService({
    required this.facade,
    required this.storage,
    required this.groupFlowService,
  });

  final Map<String, Future<void>> _avatarUpdates = {};
  int _pendingAvatarUpdates = 0;

  Future<void> _enqueueAvatar(
    String groupId,
    Uint8List bytes,
    Future<void> Function() action,
  ) {
    if (bytes.isEmpty || bytes.length > 1024 * 1024) {
      return Future.error(StateError('Invalid group avatar size'));
    }
    if (_pendingAvatarUpdates >= 32) {
      return Future.error(
        StateError('Group avatar update queue limit reached'),
      );
    }
    _pendingAvatarUpdates++;
    final previous = _avatarUpdates[groupId] ?? Future<void>.value();
    final next = previous.then((_) => action());
    final settled = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        developer.log('group avatar update failed', name: 'chat');
      },
    );
    _avatarUpdates[groupId] = settled;
    return next.whenComplete(() {
      _pendingAvatarUpdates--;
      if (identical(_avatarUpdates[groupId], settled)) {
        _avatarUpdates.remove(groupId);
      }
    });
  }

  Future<void> setGroupAvatar({
    required String groupId,
    required Map<String, Chat> chats,
    required Uint8List bytes,
    String mimeType = 'image/png',
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List plainBytes,
    })
    encryptGroupBytes,
    required void Function(String peerId) notifyMessageUpdated,
  }) => _enqueueAvatar(
    groupId,
    bytes,
    () => _setGroupAvatar(
      groupId: groupId,
      chats: chats,
      bytes: bytes,
      mimeType: mimeType,
      persistChatSummary: persistChatSummary,
      encryptGroupBytes: encryptGroupBytes,
      notifyMessageUpdated: notifyMessageUpdated,
    ),
  );

  Future<void> saveGroupAvatarBytes({
    required Chat groupChat,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
    required Future<void> Function(Chat chat) persistChatSummary,
  }) => _enqueueAvatar(
    groupChat.peerId,
    bytes,
    () => _saveGroupAvatarBytes(
      groupChat: groupChat,
      bytes: bytes,
      mimeType: mimeType,
      updatedAtMs: updatedAtMs,
      persistChatSummary: persistChatSummary,
    ),
  );

  Future<void> _setGroupAvatar({
    required String groupId,
    required Map<String, Chat> chats,
    required Uint8List bytes,
    String mimeType = 'image/png',
    required Future<void> Function(Chat chat) persistChatSummary,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List plainBytes,
    })
    encryptGroupBytes,
    required void Function(String peerId) notifyMessageUpdated,
  }) async {
    final chat = chats[groupId];
    if (chat == null || !chat.isGroup) {
      throw StateError('Group chat not found');
    }
    final owner = (chat.ownerPeerId ?? '').trim();
    if (owner.isNotEmpty && owner != facade.peerId) {
      throw StateError('Only group owner can change avatar');
    }
    if (bytes.isEmpty) {
      throw StateError('Avatar is empty');
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final stamp = now > chat.avatarUpdatedAtMs
        ? now
        : chat.avatarUpdatedAtMs + 1;
    final previousRevision = chat.avatarRevision;
    final currentRevision = previousRevision > 0
        ? previousRevision
        : (chat.avatarPath?.trim().isNotEmpty == true ? 1 : 0);
    chat.avatarRevision = currentRevision + 1;
    final stagedPath = await _stageGroupAvatarBytes(
      groupId: chat.peerId,
      bytes: bytes,
      mimeType: mimeType,
      updatedAtMs: stamp,
    );
    final previousPath = chat.avatarPath;
    try {
      await _broadcastGroupAvatarUpdate(
        groupChat: chat,
        bytes: bytes,
        mimeType: mimeType,
        updatedAtMs: stamp,
        encryptGroupBytes: encryptGroupBytes,
      );
      await _commitGroupAvatarPath(
        groupChat: chat,
        nextPath: stagedPath,
        previousPath: previousPath,
        updatedAtMs: stamp,
        persistChatSummary: persistChatSummary,
      );
      notifyMessageUpdated(groupId);
    } catch (_) {
      chat.avatarRevision = previousRevision;
      await storage.deleteMediaFile(
        stagedPath,
        peerId: groupId,
        messageId: 'group-avatar:$stamp',
      );
      rethrow;
    }
  }

  Future<void> _saveGroupAvatarBytes({
    required Chat groupChat,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
    required Future<void> Function(Chat chat) persistChatSummary,
  }) async {
    final previous = groupChat.avatarPath;
    final stagedPath = await _stageGroupAvatarBytes(
      groupId: groupChat.peerId,
      bytes: bytes,
      mimeType: mimeType,
      updatedAtMs: updatedAtMs,
    );
    try {
      await _commitGroupAvatarPath(
        groupChat: groupChat,
        nextPath: stagedPath,
        previousPath: previous,
        updatedAtMs: updatedAtMs,
        persistChatSummary: persistChatSummary,
      );
    } catch (_) {
      await storage.deleteMediaFile(
        stagedPath,
        peerId: groupChat.peerId,
        messageId: 'group-avatar:$updatedAtMs',
      );
      rethrow;
    }
  }

  Future<Chat> createGroupChat({
    required String name,
    required List<String> memberPeerIds,
    required Map<String, Chat> chats,
    bool sendInvites = true,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) async {
    final trimmedName = name.trim();
    final invitees = memberPeerIds
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (trimmedName.isEmpty) {
      throw ArgumentError('Group name is required');
    }
    if (invitees.isEmpty) {
      throw ArgumentError('At least one member is required');
    }

    invitees.sort();
    final createFingerprint = '$trimmedName|${invitees.join('|')}';
    final activeCreate = _groupCreateInFlight[createFingerprint];
    if (activeCreate != null) {
      developer.log(
        'group create join in-flight fingerprint=$createFingerprint',
        name: 'chat',
      );
      return activeCreate;
    }

    final createFuture = _createGroupChatInternal(
      trimmedName: trimmedName,
      invitees: invitees,
      chats: chats,
      sendInvites: sendInvites,
      persistChatSummary: persistChatSummary,
      notifyMessageUpdated: notifyMessageUpdated,
    );
    _groupCreateInFlight[createFingerprint] = createFuture;
    try {
      return await createFuture;
    } finally {
      _groupCreateInFlight.remove(createFingerprint);
    }
  }

  Future<void> addGroupParticipants({
    required String groupId,
    required List<String> participantPeerIds,
    required Map<String, Chat> chats,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) => _changeParticipants(
    action: _ParticipantChange.add,
    groupId: groupId,
    participantPeerIds: participantPeerIds,
    chats: chats,
    persistChatSummary: persistChatSummary,
    notifyMessageUpdated: notifyMessageUpdated,
  );

  Future<void> removeGroupParticipants({
    required String groupId,
    required List<String> participantPeerIds,
    required Map<String, Chat> chats,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) => _changeParticipants(
    action: _ParticipantChange.remove,
    groupId: groupId,
    participantPeerIds: participantPeerIds,
    chats: chats,
    persistChatSummary: persistChatSummary,
    notifyMessageUpdated: notifyMessageUpdated,
  );

  Future<void> _changeParticipants({
    required _ParticipantChange action,
    required String groupId,
    required List<String> participantPeerIds,
    required Map<String, Chat> chats,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) {
    final context = AppFileLogger.context.child();
    final adding = action == _ParticipantChange.add;
    final checkpoint = adding
        ? DiagnosticCheckpoint.groupParticipantAdd
        : DiagnosticCheckpoint.groupParticipantRemove;
    final targets = _canonicalizePeerIds(participantPeerIds);
    final removalNotice = adding ? null : Completer<void>();
    final operation = _enqueueGroupControlDispatch(
      groupId,
      () => context.trace(
        DiagnosticEventCode.groupMembershipChange,
        DiagnosticComponent.chat,
        DiagnosticStage.dispatch,
        () async {
          final chat = chats[groupId];
          if (chat == null || !chat.isGroup) {
            throw ArgumentError('Group chat not found');
          }
          _requireGroupParticipantManager(chat);
          final changed = targets
              .where(
                (id) => adding
                    ? !chat.memberPeerIds.contains(id)
                    : chat.canRemoveParticipant(facade.peerId, id),
              )
              .toList();
          if (changed.isEmpty) return;
          final before = chat.memberPeerIds.toSet();
          final updatedMembers = _canonicalizePeerIds(
            adding
                ? [...before, ...changed]
                : before.where((id) => !changed.contains(id)).toList(),
          );
          final change = (
            groupId: groupId,
            actor: facade.peerId,
            before: before,
            members: updatedMembers.toSet(),
            adding: adding,
            changed: changed,
            version: null as int?,
          );
          final ledger = groupFlowService.groupKeyService.deliveryStore;
          await ledger?.blockPublication(groupId, previousMembers: before);
          await context.trace(
            DiagnosticEventCode.groupMembershipChange,
            DiagnosticComponent.chat,
            DiagnosticStage.validation,
            () => groupFlowService.syncGroupMembershipWithRelay(
              chat,
              requireSuccess: true,
              memberAction: action.name,
              changedPeerIds: changed,
              proposedMembers: updatedMembers,
            ),
            checkpoint: checkpoint,
          );
          await ledger?.recordConfirmedMembership(change);
          groupFlowService.onDeliveryPending?.call();
          await _completeConfirmedMembership(
            change,
            chat,
            persistChatSummary,
            notifyMessageUpdated,
            removalNotice: removalNotice,
            context: context,
            checkpoint: checkpoint,
          );
        },
        checkpoint: checkpoint,
      ),
    );
    return removalNotice == null
        ? operation
        : Future.any([operation, removalNotice.future]);
  }

  Future<bool> resumeConfirmedMemberships(
    Chat? Function(String) resolve,
    Future<void> Function(Chat) persistChatSummary,
    void Function(String) notifyMessageUpdated,
  ) async {
    final ledger = groupFlowService.groupKeyService.deliveryStore;
    if (ledger == null) return false;
    final pending = await ledger.pendingMemberships(facade.peerId);
    for (final change in pending) {
      if (_groupControlDispatches.containsKey(change.groupId)) continue;
      await _enqueueGroupControlDispatch(change.groupId, () async {
        final chat = resolve(change.groupId);
        if (chat == null) return;
        final context = AppFileLogger.context.child();
        final checkpoint = change.adding
            ? DiagnosticCheckpoint.groupParticipantAdd
            : DiagnosticCheckpoint.groupParticipantRemove;
        try {
          await context.trace(
            DiagnosticEventCode.groupMembershipChange,
            DiagnosticComponent.chat,
            DiagnosticStage.recovery,
            () => _completeConfirmedMembership(
              change,
              chat,
              persistChatSummary,
              notifyMessageUpdated,
              context: context,
              checkpoint: checkpoint,
            ),
            checkpoint: checkpoint,
          );
        } catch (_) {
          // The confirmed delta stays in SQLCipher until the fanout succeeds.
        }
      });
    }
    return (await ledger.pendingMemberships(facade.peerId)).isNotEmpty;
  }

  Future<Duration?> retryPendingKeyWork(
    Chat? Function(String) resolve,
    Future<void> Function(Chat) persistChatSummary,
    void Function(String) notifyMessageUpdated,
  ) async {
    final membershipPending = await resumeConfirmedMemberships(
      resolve,
      persistChatSummary,
      notifyMessageUpdated,
    );
    final keys = await groupFlowService.retryDeliveries(resolve);
    const membershipRetry = Duration(minutes: 1);
    return membershipPending && (keys == null || keys > membershipRetry)
        ? membershipRetry
        : keys;
  }

  Future<void> _completeConfirmedMembership(
    ConfirmedGroupMembership change,
    Chat chat,
    Future<void> Function(Chat) persistChatSummary,
    void Function(String) notifyMessageUpdated, {
    Completer<void>? removalNotice,
    required DiagnosticContext context,
    required DiagnosticCheckpoint checkpoint,
  }) async {
    final local = chat.memberPeerIds.toSet();
    if (!chat.canManageParticipants(facade.peerId) ||
        !local.contains(facade.peerId) ||
        !(local.length == change.before.length &&
                local.containsAll(change.before) ||
            local.length == change.members.length &&
                local.containsAll(change.members))) {
      throw const GroupKeyRepairException(
        DiagnosticReason.groupKeyRepairMembershipChanged,
      );
    }
    final ledger = groupFlowService.groupKeyService.deliveryStore;
    chat.memberPeerIds = _canonicalizePeerIds(change.members.toList());
    if (!change.adding) {
      chat.adminPeerIds = chat.adminPeerIds
          .where(change.members.contains)
          .toList();
    }
    await context.trace(
      DiagnosticEventCode.groupMembershipChange,
      DiagnosticComponent.chat,
      DiagnosticStage.persist,
      () => persistChatSummary(chat),
      checkpoint: checkpoint,
    );
    final confirmed = Chat.fromJson(chat.toJson());
    final int version;
    final String key;
    if (change.version case final committed?) {
      final pair = await groupFlowService.groupKeyService.loadCurrentKeyPair(
        change.groupId,
      );
      if (pair?.version != committed ||
          ledger == null ||
          !await ledger.admits(change.groupId, committed, change.members)) {
        throw const GroupKeyRepairException(
          DiagnosticReason.groupKeyRepairMembershipChanged,
        );
      }
      version = committed;
      key = pair!.keyBase64;
    } else {
      final rotation = await groupFlowService.rotateGroupKeyLocally(
        confirmed,
        requirePending: ledger != null,
      );
      version = rotation.version;
      key = rotation.keyBase64;
    }
    notifyMessageUpdated(change.groupId);

    Object? enqueueError;
    Future<void> enqueue(Future<void> Function() send) async {
      try {
        await send();
      } catch (error) {
        enqueueError ??= error;
      }
    }

    final action = change.adding ? 'add' : 'group_remove_member';
    Future<void> sendRoster(List<String> recipients) =>
        groupFlowService.broadcastGroupMembersUpdate(
          groupChat: confirmed,
          recipients: recipients,
          action: action,
          changedPeerIds: change.changed,
          requireQueued: true,
          membershipVersion: ledger == null ? null : version,
        );
    if (change.adding) {
      await enqueue(
        () => groupFlowService.sendGroupInvites(
          confirmed,
          recipients: change.changed,
          requireQueued: true,
        ),
      );
    } else {
      await enqueue(() => sendRoster(change.changed));
      if (enqueueError == null) removalNotice?.complete();
      await enqueue(() => sendRoster(confirmed.memberPeerIds));
    }
    await enqueue(
      () => groupFlowService.sendGroupKeyToRecipients(
        confirmed,
        confirmed.memberPeerIds,
        groupKeyBase64: key,
        keyVersion: version,
        requireEnqueue: true,
      ),
    );
    if (change.adding) await enqueue(() => sendRoster(confirmed.memberPeerIds));
    if (enqueueError != null) throw enqueueError!;
    await ledger?.finishMembership(change, version);
  }

  Future<void> _enqueueGroupControlDispatch(
    String groupId,
    Future<void> Function() dispatch,
  ) {
    final previous = _groupControlDispatches[groupId] ?? Future<void>.value();
    final next = previous.then((_) => dispatch());
    final settled = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppFileLogger.context.event(
          DiagnosticEventCode.chatSend,
          DiagnosticComponent.chat,
          DiagnosticStage.dispatch,
          DiagnosticResult.failed,
          checkpoint: DiagnosticCheckpoint.chatControlGroupMembers,
          reason: classifyDiagnosticError(error),
        );
      },
    );
    _groupControlDispatches[groupId] = settled;
    unawaited(
      settled.then((_) {
        if (identical(_groupControlDispatches[groupId], settled)) {
          _groupControlDispatches.remove(groupId);
        }
      }),
    );
    return next;
  }

  Future<void> setGroupAdministrators({
    required String groupId,
    required List<String> administratorPeerIds,
    required Map<String, Chat> chats,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) => _enqueueGroupControlDispatch(groupId, () async {
    final chat = chats[groupId];
    if (chat == null || !chat.isGroup) {
      throw ArgumentError('Group chat not found');
    }
    if (!chat.isOwner(facade.peerId)) {
      throw StateError('Only group owner can manage administrators');
    }
    final owner = chat.ownerPeerId!.trim();
    final members = chat.memberPeerIds.toSet();
    final next =
        administratorPeerIds
            .map((peerId) => peerId.trim())
            .where(
              (peerId) =>
                  peerId.isNotEmpty &&
                  peerId != owner &&
                  members.contains(peerId),
            )
            .toSet()
            .toList(growable: false)
          ..sort();
    if (_samePeerIds(chat.adminPeerIds, next)) return;
    final previous = chat.adminPeerIds.toSet();
    final previousAdminPeerIds = chat.adminPeerIds.toList(growable: false);
    final previousDelegationVersion = chat.delegationVersion;
    final previousDelegations = Map<String, Map<String, dynamic>>.from(
      chat.adminDelegations,
    );
    chat.adminPeerIds = next;
    // A role change invalidates every previously issued relay delegation. The
    // owner will distribute replacement tokens under this monotonic version.
    chat.delegationVersion += 1;
    try {
      final delegations = await facade.issueRelayGroupAdminDelegations(
        groupId: chat.peerId,
        ownerPeerId: owner,
        adminPeerIds: next,
        delegationVersion: chat.delegationVersion,
      );
      chat.adminDelegations = <String, Map<String, dynamic>>{
        for (final token in delegations)
          if (token['adminPeerId'] is String)
            token['adminPeerId'] as String: token,
      };
      await groupFlowService.syncGroupMembershipWithRelay(
        chat,
        rotateDelegations: true,
        requireSuccess: true,
      );
    } catch (_) {
      chat.adminPeerIds = previousAdminPeerIds;
      chat.delegationVersion = previousDelegationVersion;
      chat.adminDelegations = previousDelegations;
      rethrow;
    }
    final changedPeerIds = next
        .where((peerId) => !previous.contains(peerId))
        .toList(growable: false);
    // Prepare the owner's ACK before making the new authority visible. The
    // transport admission still requires the committed moderator role.
    await groupFlowService.acknowledgeForNewModerators(
      chat,
      changedPeerIds.toSet(),
    );
    await persistChatSummary(chat);
    notifyMessageUpdated(groupId);
    await groupFlowService.broadcastGroupMembersUpdate(
      groupChat: chat,
      recipients: chat.memberPeerIds.toList(growable: false),
      action: 'set_admin',
      changedPeerIds: changedPeerIds,
      requireQueued: true,
    );
  });

  bool _samePeerIds(List<String> first, List<String> second) =>
      first.toSet().length == second.toSet().length &&
      first.toSet().containsAll(second);

  Future<void> renameGroupChat({
    required String groupId,
    required String newName,
    required Map<String, Chat> chats,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) async {
    final chat = chats[groupId];
    if (chat == null || !chat.isGroup) {
      throw ArgumentError('Group chat not found');
    }
    final trimmed = newName.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Group name is required');
    }
    if (!chat.memberPeerIds.contains(facade.peerId)) {
      throw StateError('Only group members can rename group chat');
    }
    chat.name = trimmed;
    await persistChatSummary(chat);
    await groupFlowService.broadcastGroupMembersUpdate(
      groupChat: chat,
      recipients: <String>{...chat.memberPeerIds}.toList(growable: false),
      action: 'rename',
      changedPeerIds: const <String>[],
    );
    notifyMessageUpdated(groupId);
  }

  String _avatarExtensionForMime(String mimeType) {
    final normalized = mimeType.toLowerCase();
    if (normalized.contains('png')) {
      return 'png';
    }
    if (normalized.contains('webp')) {
      return 'webp';
    }
    return 'jpg';
  }

  void _requireGroupParticipantManager(Chat chat) {
    if (!chat.canManageParticipants(facade.peerId)) {
      throw StateError(
        'Only group owner or administrator can manage participants',
      );
    }
  }

  Future<void> _broadcastGroupAvatarUpdate({
    required Chat groupChat,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
    required Future<Uint8List?> Function({
      required String groupId,
      required Uint8List plainBytes,
    })
    encryptGroupBytes,
  }) async {
    final recipients = groupFlowService.collectGroupRecipients(groupChat);
    if (recipients.isEmpty) {
      return;
    }

    final messageId = 'avatar:$updatedAtMs';
    await groupFlowService.ensureGroupKey(groupChat);
    final encryptedBytes = await encryptGroupBytes(
      groupId: groupChat.peerId,
      plainBytes: bytes,
    );
    if (encryptedBytes == null) {
      throw GroupKeyUnavailableException(groupChat.peerId);
    }
    final payloadBytes = encryptedBytes;
    final blobId = await facade.uploadBlob(
      scopeKind: RelayBlobScopeKind.group,
      targetId: groupChat.peerId,
      fileName: 'group_avatar.${_avatarExtensionForMime(mimeType)}',
      mimeType: mimeType,
      bytes: payloadBytes,
      blobId: 'blob:${groupChat.peerId}:$messageId',
    );
    await groupFlowService.broadcastGroupMembersUpdate(
      groupChat: groupChat,
      recipients: recipients,
      action: 'avatar',
      changedPeerIds: const <String>[],
      avatarBlobId: blobId,
      avatarMimeType: mimeType,
      avatarFileSizeBytes: bytes.length,
      avatarUpdatedAtMs: updatedAtMs,
    );
  }

  Future<Chat> _createGroupChatInternal({
    required String trimmedName,
    required List<String> invitees,
    required Map<String, Chat> chats,
    required bool sendInvites,
    required Future<void> Function(Chat chat) persistChatSummary,
    required void Function(String peerId) notifyMessageUpdated,
  }) async {
    final groupId = 'group:${DateTime.now().microsecondsSinceEpoch}';
    final allMembers = _canonicalizePeerIds(<String>[
      ...invitees,
      facade.peerId,
    ]);
    final chat = Chat(
      peerId: groupId,
      name: trimmedName,
      isGroup: true,
      memberPeerIds: allMembers,
      ownerPeerId: facade.peerId,
      messagesLoaded: true,
      hasMoreMessages: false,
    );
    chats[groupId] = chat;
    try {
      await groupFlowService.syncGroupMembershipWithRelay(
        chat,
        requireSuccess: true,
      );
      final rotation = await groupFlowService.rotateGroupKeyLocally(
        chat,
        creating: true,
      );
      await persistChatSummary(chat);
      if (sendInvites) {
        await groupFlowService.sendGroupInvites(chat, recipients: invitees);
        await groupFlowService.distributeGroupKey(
          chat,
          recipients: allMembers,
          rotation: rotation,
        );
      }
    } catch (error) {
      if (identical(chats[groupId], chat)) {
        chats.remove(groupId);
      }
      try {
        await groupFlowService.groupKeyService.deleteGroupKeys(groupId);
      } catch (cleanupError) {
        developer.log(
          'group create cleanup failed group=$groupId error=$cleanupError',
          name: 'chat',
        );
      }
      developer.log(
        'group create rolled back group=$groupId error=$error',
        name: 'chat',
      );
      rethrow;
    }
    notifyMessageUpdated(groupId);
    return chat;
  }

  Future<String> _stageGroupAvatarBytes({
    required String groupId,
    required Uint8List bytes,
    required String mimeType,
    required int updatedAtMs,
  }) async {
    if (bytes.isEmpty || bytes.length > 1024 * 1024) {
      throw StateError('Invalid group avatar size');
    }
    final ext = _avatarExtensionForMime(mimeType);
    final path = await storage.saveMediaBytes(
      peerId: groupId,
      messageId: 'group-avatar:$updatedAtMs',
      fileName: 'group_avatar.$ext',
      bytes: bytes,
    );
    if (path.isEmpty) {
      throw StateError('Failed to save avatar');
    }
    return path;
  }

  Future<void> _commitGroupAvatarPath({
    required Chat groupChat,
    required String nextPath,
    required String? previousPath,
    required int updatedAtMs,
    required Future<void> Function(Chat chat) persistChatSummary,
  }) async {
    final previousVersion = groupChat.avatarUpdatedAtMs;
    groupChat.avatarPath = nextPath;
    groupChat.avatarUpdatedAtMs = updatedAtMs;
    try {
      await persistChatSummary(groupChat);
    } catch (_) {
      groupChat.avatarPath = previousPath;
      groupChat.avatarUpdatedAtMs = previousVersion;
      rethrow;
    }
    try {
      await storage.deleteMediaFile(
        nextPath,
        peerId: groupChat.peerId,
        messageId: 'group-avatar:$updatedAtMs',
      );
    } catch (_) {
      developer.log(
        'committed group avatar staging cleanup failed',
        name: 'chat',
      );
    }
    if (previousPath != null && previousPath.isNotEmpty) {
      try {
        await storage.deleteMediaFile(previousPath);
      } catch (_) {
        developer.log('obsolete group avatar cleanup failed', name: 'chat');
      }
    }
  }

  List<String> _canonicalizePeerIds(List<String> peerIds) {
    final normalized = peerIds
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false);
    normalized.sort();
    return normalized;
  }
}
