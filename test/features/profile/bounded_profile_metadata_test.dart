// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/features/contacts/domain/contact.dart';
import 'package:peerlink/features/contacts/infrastructure/contacts_repository.dart';
import 'package:peerlink/features/profile/application/bounded_profile_metadata_inbound_handler.dart';
import 'package:peerlink/features/profile/application/profile_metadata_service.dart';
import 'package:peerlink/features/profile/infrastructure/settings_peer_profile_store.dart';

void main() {
  late Directory root;
  late StorageService storage;
  late SettingsPeerProfileStore profiles;
  late ContactsRepository contacts;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bounded-profile-');
    await StorageService.resetForTesting();
    storage = StorageService();
    await storage.initForTesting(rootDirectory: root);
    profiles = SettingsPeerProfileStore(storage: storage);
    contacts = ContactsRepository(storage: storage);
  });
  tearDown(() async {
    await StorageService.resetForTesting();
    await root.delete(recursive: true);
  });

  Future<void> commit({
    void Function()? check,
    Future<void> Function(String)? apply,
    int stamp = 42,
  }) => profiles.commitBoundedUsername(
    'peer',
    ProfileUsernameUpdate('PRIVATE_USERNAME', 'PRIVATE_ABOUT', stamp),
    check: check ?? () {},
    applyContact:
        apply ??
        (name) => contacts.applyBoundedRemoteUsername(
          peerId: 'peer',
          username: name,
          check: check ?? () {},
        ),
  );
  Future<Object?> marker() => storage.getSettings().readBoundedPath([
    'peer_profile_username_updated_at_v1',
    'peer',
  ]);

  test(
    'manual names survive; replay is idempotent and older updates cannot regress metadata',
    () async {
      await contacts.save(
        Contact(
          peerId: 'peer',
          name: 'Manual',
          displayNameSource: ContactDisplayNameSource.manual,
        ),
      );
      await storage.getSettings().put('peerlink.remote_profiles.v1', {
        'sibling': {'displayName': 'Retain'},
      });
      await commit();
      await commit();
      await commit(stamp: 41);
      expect(await marker(), 42);
      expect(
        (await profiles.readBoundedProfile('peer'))!.displayName,
        'PRIVATE_USERNAME',
      );
      expect(await contacts.readBoundedDisplayName('peer'), 'Manual');
      expect(
        await storage.getSettings().readBoundedPath([
          'peerlink.remote_profiles.v1',
          'sibling',
          'displayName',
        ]),
        'Retain',
      );
    },
  );

  test(
    'overlapping username updates serialize and preserve newest timestamp',
    () async {
      final contactStarted = Completer<void>();
      final allowFirst = Completer<void>();
      final first = commit(
        stamp: 42,
        apply: (_) async {
          contactStarted.complete();
          await allowFirst.future;
        },
      );
      await contactStarted.future;
      var secondEntered = false;
      final second = commit(
        stamp: 43,
        check: () {
          secondEntered = true;
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(secondEntered, isFalse);
      allowFirst.complete();
      await Future.wait([first, second]);
      expect(await marker(), 43);
      expect((await profiles.readBoundedProfile('peer'))!.updatedAtMs, 43);
      expect(
        (await profiles.readBoundedProfile('peer'))!.displayName,
        'PRIVATE_USERNAME',
      );
    },
  );

  test(
    'existing automatic contact is updated; unknown peer never becomes contact',
    () async {
      await commit();
      expect(await storage.getContacts().readBoundedPath(['peer']), isNull);
      await contacts.save(
        Contact(
          peerId: 'peer',
          name: 'Old',
          displayNameSource: ContactDisplayNameSource.inviteUsername,
        ),
      );
      await commit(stamp: 43);
      expect(await contacts.readBoundedDisplayName('peer'), 'PRIVATE_USERNAME');
    },
  );

  for (final failure in ['write', 'cancel', 'deadline']) {
    test(
      'partial $failure leaves marker absent and replay repairs durable state',
      () async {
        await contacts.save(
          Contact(
            peerId: 'peer',
            name: 'Old',
            displayNameSource: ContactDisplayNameSource.inviteUsername,
          ),
        );
        var stopped = false;
        final token = InboundCancellation();
        final execution = InboundExecution(
          deadline: DateTime.now().add(const Duration(seconds: 18)),
          cancellation: token,
        );
        final records = <String>[];
        final logger = DiagnosticLogger(
          console: records.add,
          file: records.add,
          enabled: (_) => true,
        );
        final observed = InboundExecution(
          deadline: execution.deadline,
          cancellation: token,
          diagnostic: logger.context(),
        );
        final handler = BoundedProfileMetadataInboundHandler(
          execution: observed,
          commit: (peer, update) => commit(
            check: () {
              if (failure == 'deadline' && stopped) {
                throw const InboundStopped(
                  InboundRunStatus.deadlineReached,
                  reason: DiagnosticReason.nseExpiration,
                );
              }
              observed.check();
            },
            apply: (_) async {
              stopped = true;
              if (failure == 'write') throw StateError('PRIVATE_RAW_ERROR');
              if (failure == 'cancel') token.cancel();
            },
          ),
        );
        await expectLater(
          handler.handleIncomingUsernameUpdate(
            'peer',
            jsonEncode({
              'type': 'username_update',
              'v': 1,
              'username': 'PRIVATE_USERNAME',
              'updatedAtMs': 42,
            }),
          ),
          throwsA(isA<InboundStopped>()),
        );
        expect(await marker(), isNull);
        // Simulate a new callback after a crash/timeout, without cached state.
        profiles = SettingsPeerProfileStore(storage: storage);
        await commit();
        expect(await marker(), 42);
        expect(
          await contacts.readBoundedDisplayName('peer'),
          'PRIVATE_USERNAME',
        );
        final events = records.map(jsonDecode).whereType<Map>();
        expect(
          events.any(
            (e) =>
                e['checkpoint'] == 'chat_control_profile_username' &&
                e['result'] != 'success' &&
                e['reason_code'] != 'none',
          ),
          true,
        );
        expect(
          events.every(
            (e) =>
                e['operation_id'] == observed.diagnostic.operationId &&
                e['run_id'] == observed.diagnostic.runId,
          ),
          true,
        );
        for (final secret in [
          'PRIVATE_USERNAME',
          'PRIVATE_RAW_ERROR',
          root.path,
        ]) {
          expect(records.join(), isNot(contains(secret)));
        }
      },
    );
  }

  for (final payload in [
    '{}',
    'not-json',
    jsonEncode({
      'type': 'username_update',
      'v': 1,
      'username': 'x',
      'updatedAtMs': 0,
    }),
    jsonEncode({
      'type': 'username_update',
      'v': 1,
      'username': 'x' * 65,
      'updatedAtMs': 1,
    }),
  ]) {
    test(
      'invalid control is deferred without persistence: ${payload.length}',
      () async {
        var writes = 0;
        final handler = BoundedProfileMetadataInboundHandler(
          execution: InboundExecution(
            deadline: DateTime.now().add(const Duration(seconds: 18)),
            cancellation: InboundCancellation(),
          ),
          commit: (_, _) async {
            writes++;
          },
        );
        await expectLater(
          handler.handleIncomingUsernameUpdate('peer', payload),
          throwsA(isA<InboundStopped>()),
        );
        expect(writes, 0);
      },
    );
  }

  test(
    'selected-path transaction rolls back all changes on invalid parent',
    () async {
      final settings = storage.getSettings();
      await settings.put('scalar', 7);
      await expectLater(
        settings.updateBoundedPaths([
          ['first'],
          ['scalar', 'child'],
        ], (_) => ['new', 'invalid']),
        throwsStateError,
      );
      expect(await settings.readBoundedPath(['first']), isNull);
      expect(await settings.readBoundedPath(['scalar']), 7);
    },
  );
}
