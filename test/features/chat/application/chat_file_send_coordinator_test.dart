// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/features/chat/application/chat_file_send_coordinator.dart';
import 'package:peerlink/features/chat/application/chat_file_transfer_coordinator.dart';
import 'package:peerlink/features/chat/application/chat_controller_parts.dart';
import 'package:peerlink/features/chat/domain/chat.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import 'package:peerlink/core/relay/relay_transfer_status.dart';
import 'dart:async';

class _Transfers extends Fake implements ChatFileTransferCoordinator {
  _Transfers(this.events);
  final List<String> events;
  @override
  void enqueue(QueuedFileTransfer item) {
    expect(item.filePath, 'canonical');
    events.add('enqueue');
  }
}

void main() {
  test(
    'preparation appears before durable import completes; no early enqueue',
    () async {
      final events = <String>[];
      final chat = Chat(peerId: 'peer', name: 'Peer');
      final imported = Completer<String>();
      final started = Completer<void>();
      final coordinator = ChatFileSendCoordinator(
        commitBeforeEnqueue: true,
        fileTransferCoordinator: _Transfers(events),
        ensureChatLoaded: (_) async {},
        ensureChat: (_) => chat,
        nextLocalMessageId: () => 'message',
        persistLoadedChat: (_) async => events.add('commit'),
        replySenderLabel: (_, _) => null,
        replyTextPreview: (_) => null,
        replyKind: (_) => null,
        logQueue: (_) {},
        notifyMessageUpdated: (_) => events.add('notify'),
        refreshQueuedFileStatuses: () {},
        drainFileQueue: () async {},
        saveMediaFile:
            ({
              required peerId,
              required messageId,
              required fileName,
              required sourcePath,
            }) {
              started.complete();
              return imported.future;
            },
        saveMediaBytes:
            ({
              required peerId,
              required messageId,
              required fileName,
              required bytes,
            }) async => 'canonical',
        ensureThumbnail: (_) async => null,
      );
      final sending = coordinator.sendFile(
        'peer',
        fileName: 'clip.mp4',
        filePath: 'picker',
        fileSizeBytes: 9,
      );
      await started.future;
      expect(chat.messages.single.status, MessageStatus.sending);
      expect(
        chat.messages.single.transferStatus,
        RelayTransferStatus.outgoingPreparing,
      );
      expect(chat.messages.single.localFilePath, isNull);
      expect(events, ['notify']);
      imported.complete('canonical');
      await sending;
      expect(events.indexOf('commit'), lessThan(events.indexOf('enqueue')));
      expect(chat.messages.single.localFilePath, 'canonical');
    },
  );
  for (final failure in ['none', 'commit', 'cleanup']) {
    test(
      'durable import and message commit precede enqueue; cleanup follows: $failure',
      () async {
        final events = <String>[];
        final chat = Chat(peerId: 'peer', name: 'Peer');
        final coordinator = ChatFileSendCoordinator(
          commitBeforeEnqueue: true,
          fileTransferCoordinator: _Transfers(events),
          ensureChatLoaded: (_) async {},
          ensureChat: (_) => chat,
          nextLocalMessageId: () => 'message',
          persistLoadedChat: (_) async {
            events.add('commit');
            if (failure == 'commit') throw StateError('fixture');
          },
          cleanupPickedMedia: () async {
            events.add('cleanup');
            if (failure == 'cleanup') throw StateError('fixture');
          },
          replySenderLabel: (_, _) => null,
          replyTextPreview: (_) => null,
          replyKind: (_) => null,
          logQueue: (_) {},
          notifyMessageUpdated: (_) {},
          refreshQueuedFileStatuses: () {},
          drainFileQueue: () async {},
          saveMediaFile:
              ({
                required peerId,
                required messageId,
                required fileName,
                required sourcePath,
              }) async {
                events.add('import');
                return 'canonical';
              },
          saveMediaBytes:
              ({
                required peerId,
                required messageId,
                required fileName,
                required bytes,
              }) async => 'canonical',
          ensureThumbnail: (_) async => null,
        );
        final send = coordinator.sendFile(
          'peer',
          fileName: 'picked.jpg',
          filePath: 'picker',
          fileSizeBytes: 3,
        );
        if (failure == 'commit') {
          await expectLater(send, throwsStateError);
          expect(events, ['import', 'commit']);
        } else {
          await send;
          await Future<void>.delayed(Duration.zero);
          expect(events.take(4), ['import', 'commit', 'enqueue', 'cleanup']);
        }
      },
    );
  }

  for (final failImport in [false, true]) {
    test(
      'selected file is visible while picker import is still pending: $failImport',
      () async {
        final events = <String>[];
        final chat = Chat(peerId: 'peer', name: 'Peer');
        final preparation = Completer<String>();
        final notified = Completer<void>();
        final drained = Completer<void>();
        final coordinator = ChatFileSendCoordinator(
          commitBeforeEnqueue: true,
          fileTransferCoordinator: _Transfers(events),
          ensureChatLoaded: (_) async {},
          ensureChat: (_) => chat,
          nextLocalMessageId: () => 'message',
          persistLoadedChat: (_) async => events.add('commit'),
          cleanupPickedMedia: () async => events.add('cleanup'),
          replySenderLabel: (_, _) => null,
          replyTextPreview: (_) => null,
          replyKind: (_) => null,
          logQueue: (_) {},
          notifyMessageUpdated: (_) {
            if (!notified.isCompleted) notified.complete();
          },
          refreshQueuedFileStatuses: () {},
          drainFileQueue: () => drained.future,
          saveMediaFile:
              ({
                required peerId,
                required messageId,
                required fileName,
                required sourcePath,
              }) async => 'canonical',
          saveMediaBytes:
              ({
                required peerId,
                required messageId,
                required fileName,
                required bytes,
              }) async => 'canonical',
          ensureThumbnail: (_) async => null,
        );
        final sending = coordinator.sendFile(
          'peer',
          fileName: 'clip.mp4',
          preparingFilePath: preparation.future,
          fileSizeBytes: 3,
        );
        await notified.future;
        expect(
          chat.messages.single.transferStatus,
          RelayTransferStatus.outgoingPreparing,
        );
        expect(chat.messages.single.localFilePath, isNull);
        expect(events, isEmpty);
        if (failImport) {
          preparation.completeError(StateError('Import failed'));
          await expectLater(sending, throwsStateError);
          expect(chat.messages.single.status, MessageStatus.failed);
          expect(events, isEmpty);
        } else {
          preparation.complete('canonical');
          await sending;
          expect(events, ['commit', 'enqueue']);
          drained.complete();
          await Future<void>.delayed(Duration.zero);
          expect(events.last, 'cleanup');
        }
      },
    );
  }
}
