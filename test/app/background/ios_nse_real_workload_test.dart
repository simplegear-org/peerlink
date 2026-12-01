// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/app/composition/ios_nse_real_workload_composition.dart';
import 'package:peerlink/core/messaging/inbound_execution.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  for (final workload in [NseWorkload.w2, NseWorkload.w4, NseWorkload.w5]) {
    for (final preview in [false, true]) {
      test(
        'bounded receiving ${workload.name} preview=$preview, no replay presentation',
        () async {
          final root = await Directory.systemTemp.createTemp(
            'nse-presentation-',
          );
          try {
            await runNseRealWorkload(
              root,
              workload,
              preparedRoot: root,
              prepareOnly: true,
              previewEnabled: preview,
              checkpoint: (_) async {},
            );
            var notifications = 0;
            var committed = false;
            var ledger = false;
            var ack = false;
            for (var run = 0; run < 2; run++) {
              await runNseRealWorkload(
                root,
                workload,
                preparedRoot: root,
                checkpoint: (phase) async {
                  if (phase == NseWorkloadPhase.afterCommit) committed = true;
                  if (phase == NseWorkloadPhase.ledgerBeforeAck) ledger = true;
                  if (phase == NseWorkloadPhase.afterAck) ack = true;
                },
                present: (projection) async {
                  notifications++;
                  expect(committed && ledger && ack, true);
                  expect(projection.previewEnabled, preview);
                  expect(
                    projection.body.contains('synthetic text'),
                    preview && workload != NseWorkload.w5,
                  );
                  if (workload == NseWorkload.w4) {
                    expect(projection.title, 'Synthetic group');
                  }
                  if (workload == NseWorkload.w5) {
                    expect(projection.body, startsWith('Фото'));
                  }
                },
              );
            }
            expect(notifications, 1);
          } finally {
            await root.delete(recursive: true);
          }
        },
      );
    }
  }
  test('W9 replay keeps the native request cancellation token', () async {
    final root = await Directory.systemTemp.createTemp('nse-w9-token-');
    final token = InboundCancellation();
    var replayed = false;
    try {
      await runNseRealWorkload(
        root,
        NseWorkload.w9,
        cancellation: token,
        checkpoint: (phase) async {
          if (phase == NseWorkloadPhase.replay) replayed = true;
        },
      );
      expect(replayed, isTrue);
      expect(token.isCancelled, isFalse);
    } finally {
      await root.delete(recursive: true);
    }
  });
  for (final scenario in [
    (NseWorkloadPhase.relayResponse, false, 0, 0, 0),
    (NseWorkloadPhase.beforeChatCommit, false, 0, 0, 0),
    (NseWorkloadPhase.afterCommit, false, 1, 0, 0),
    (NseWorkloadPhase.ledgerBeforeAck, false, 1, 1, 0),
    (NseWorkloadPhase.ackNetworkWait, false, 1, 1, 0),
    (NseWorkloadPhase.partialCiphertext, true, 1, 1, 1),
    (NseWorkloadPhase.mediaDecrypted, true, 1, 1, 1),
  ]) {
    test('active cancellation SQLCipher/replay ${scenario.$1.name}', () async {
      final root = await Directory.systemTemp.createTemp('nse-expiry-');
      final workload = scenario.$2 ? NseWorkload.w5 : NseWorkload.w2;
      try {
        await runNseRealWorkload(
          root,
          workload,
          preparedRoot: root,
          prepareOnly: true,
          checkpoint: (_) async {},
        );
        final token = InboundCancellation();
        var acks = 0;
        var reached = false;
        await runNseRealWorkload(
          root,
          workload,
          preparedRoot: root,
          cancellation: token,
          checkpoint: (phase) async {
            if (phase == NseWorkloadPhase.afterAck) acks++;
            if (phase == scenario.$1) {
              reached = true;
              token.cancel();
            }
          },
        );
        expect(reached, isTrue);
        expect(acks, scenario.$5);
        final fixture =
            jsonDecode(await File('${root.path}/fixture.json').readAsString())
                as Map;
        final db = sqlite3.open(
          '${root.path}/${CanonicalDatabase.relativePath}',
        );
        try {
          CanonicalDatabase.configure(
            db,
            (fixture['secrets'] as Map)[CanonicalDatabase.keyName] as String,
          );
          expect(
            db.select('PRAGMA integrity_check').single.values.single,
            'ok',
          );
          expect(
            db.select('SELECT COUNT(*) n FROM chat_messages').single['n'],
            scenario.$3,
          );
          expect(
            db.select('SELECT COUNT(*) n FROM delivered_envelopes').single['n'],
            scenario.$4,
          );
          if (scenario.$2) {
            final message =
                jsonDecode(
                      db
                              .select('SELECT payload_json FROM chat_messages')
                              .single['payload_json']
                          as String,
                    )
                    as Map;
            expect(message['localFilePath'], isNull);
          }
        } finally {
          db.close();
        }
        for (var i = 0; i < 2; i++) {
          // Real owners reopen the durable fixture; this is host reopen evidence,
          // independent OS process replay is covered in the process suite.
          await runNseRealWorkload(
            root,
            workload,
            preparedRoot: root,
            checkpoint: (_) async {},
          );
        }
      } finally {
        await root.delete(recursive: true);
      }
    });
  }
  test(
    'bounded fixture never starts foreground polling during a long tail',
    () async {
      final root = await Directory.systemTemp.createTemp('nse-no-poller-');
      var acknowledgements = 0;
      try {
        await runNseRealWorkload(
          root,
          NseWorkload.w2,
          checkpoint: (phase) async {
            if (phase == NseWorkloadPhase.afterAck) acknowledgements++;
            if (phase == NseWorkloadPhase.beforeDispose) {
              await Future<void>.delayed(const Duration(seconds: 3));
            }
          },
        );
        expect(acknowledgements, 1);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
  test('small media fixture decodes as an actual image', () async {
    final codec = await ui.instantiateImageCodec(createNseSyntheticMedia(68));
    try {
      final frame = await codec.getNextFrame();
      try {
        expect(frame.image.width, 1);
        expect(frame.image.height, 1);
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  });
  // Intentionally no Flutter binding or secure-store mock: a plugin escape
  // must fail, just as it would in the extension without registration.
  for (final workload in NseWorkload.values) {
    test('${workload.name}: real owners, isolated storage, cleanup', () async {
      final root = await Directory.systemTemp.createTemp('nse-acceptance-');
      final phases = <NseWorkloadPhase>[];
      try {
        await runNseRealWorkload(
          root,
          workload,
          checkpoint: (phase) async {
            phases.add(phase);
          },
        );
        expect(
          phases,
          containsAllInOrder([
            NseWorkloadPhase.storageReady,
            NseWorkloadPhase.cryptoReady,
            NseWorkloadPhase.beforeDispose,
            NseWorkloadPhase.afterDispose,
          ]),
        );
        if (![
          NseWorkload.w5,
          NseWorkload.w6,
          NseWorkload.w7,
        ].contains(workload)) {
          expect(phases, isNot(contains(NseWorkloadPhase.mediaDownload)));
        }
        expect(await root.list().toList(), isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
  for (final signature in [true, false]) {
    test(
      '${signature ? 'invalid signature' : 'relay unavailable'}: no commit/ACK',
      () async {
        final root = await Directory.systemTemp.createTemp('nse-failure-');
        try {
          await runNseRealWorkload(
            root,
            NseWorkload.w2,
            checkpoint: (_) async {},
            corruptSignature: signature,
            unavailableRelay: !signature,
          );
          expect(await root.list().toList(), isEmpty);
        } finally {
          await root.delete(recursive: true);
        }
      },
    );
  }
  test(
    'lost diagnostic checkpoint cannot skip storage/root disposal',
    () async {
      final root = await Directory.systemTemp.createTemp('nse-bridge-failure-');
      try {
        await expectLater(
          runNseRealWorkload(
            root,
            NseWorkload.w2,
            checkpoint: (phase) async {
              if (phase == NseWorkloadPhase.beforeDispose) {
                throw StateError('Lost bridge');
              }
            },
          ),
          throwsStateError,
        );
        expect(await root.list().toList(), isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
}
