// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:cross_file/cross_file.dart';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/media/application/media_picker_access.dart';
import 'package:peerlink/features/media/infrastructure/sdk_media_picker.dart';
import 'package:peerlink/features/media/infrastructure/canonical_media_store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/chat/domain/message.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

final class _PickedFile extends PlatformFile {
  _PickedFile(this.file);
  final File file;
  @override
  String get name => file.uri.pathSegments.last;
  @override
  Uri get uri => file.uri;
  @override
  XFile get xFile => XFile(file.path);
  @override
  int lengthSync() => file.lengthSync();
  @override
  Future<int> length() => file.length();
  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();
  @override
  Stream<Uint8List> readAsByteStream() =>
      file.openRead().map(Uint8List.fromList);
}

class _DelayedImport implements PickedMediaImport {
  final ready = Completer<String>();
  @override
  Future<String> importPickedMedia(PickedMediaSource source, int maxBytes) =>
      ready.future;
}

void main() {
  late Directory temp;
  late StorageService storage;
  late _Secrets secrets;
  setUp(() async {
    temp = Directory(
      await (await Directory.systemTemp.createTemp(
        'sdk-picker-test-',
      )).resolveSymbolicLinks(),
    );
    secrets = _Secrets();
    storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => Directory('${temp.path}/store'),
    );
    await storage.init();
  });
  tearDown(() async {
    await storage.dispose();
    await temp.delete(recursive: true);
  });
  Future<File> source([String name = 'source.jpg']) async =>
      File('${temp.path}/$name')..writeAsBytesSync([1, 2, 3]);

  for (final ownership in PickedMediaOwnership.values) {
    test(
      'picker import waits for an active chat progress writer: $ownership',
      () async {
        final file = await source('next.jpg');
        final writing = Completer<void>();
        final release = Completer<void>();
        final writer = ChatDatabaseService.instance.transaction(() async {
          await ChatDatabaseService.instance.customStatement(
            "INSERT INTO media_gc VALUES ('00000000000000000000000000000000')",
          );
          writing.complete();
          await release.future;
        });
        await writing.future;
        final importing = storage.importPickedMedia(
          PickedMediaSource(
            path: file.path,
            name: 'next.jpg',
            ownership: ownership,
          ),
          10,
        );
        final assertion = expectLater(importing, completes);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        release.complete();
        await writer;
        await assertion;
        final path = await importing;
        expect(await storage.readMediaBytes(path, 10), [1, 2, 3]);
        expect(
          await file.exists(),
          ownership != PickedMediaOwnership.sdkTemporaryCopy,
        );
      },
    );
  }

  test(
    'second picker attachment survives concurrent first outbound read',
    () async {
      final first = await source('first.jpg');
      final second = await source('second.jpg');
      await second.writeAsBytes([4, 5, 6]);
      final picker = SdkMediaPicker(
        importer: storage,
        access: storage,
        pickFiles: (_) async => [_PickedFile(first), _PickedFile(second)],
      );
      final reads = <Future<Uint8List>>[];
      final paths = <String>[];
      final writers = <Future<void>>[];
      await picker.pickMedia(
        kind: MediaPickerKind.media,
        maxBytes: 10,
        onPreparingFile: (pending) async {
          final imported = await pending.canonicalPath;
          final path = await storage.saveMediaFile(
            peerId: 'peer',
            messageId: pending.name,
            fileName: pending.name,
            sourcePath: imported,
          );
          paths.add(path);
          await ChatDatabaseService.instance.upsertMessage(
            Message(
              id: pending.name,
              peerId: 'peer',
              text: pending.name,
              incoming: false,
              timestamp: DateTime.now(),
              kind: MessageKind.file,
              localFilePath: path,
              fileName: pending.name,
              status: MessageStatus.sending,
            ).toPersistentJson(),
          );
          reads.add(storage.readMediaBytes(path, 10));
          if (paths.length == 1) {
            final writing = Completer<void>();
            writers.add(
              ChatDatabaseService.instance.transaction(() async {
                await ChatDatabaseService.instance.customStatement(
                  "UPDATE chat_messages SET timestamp_ms=timestamp_ms WHERE peer_id='peer'",
                );
                writing.complete();
                await Future<void>.delayed(const Duration(milliseconds: 150));
              }),
            );
            await writing.future;
          }
        },
      );
      expect(await Future.wait(reads), [
        [1, 2, 3],
        [4, 5, 6],
      ]);
      await Future.wait(writers);
      await storage.cleanupPickedMedia();
      expect(await storage.readMediaBytes(paths[1], 10), [4, 5, 6]);
      await storage.dispose();
      await storage.init();
      expect(await storage.readMediaBytes(paths[0], 10), [1, 2, 3]);
      expect(await storage.readMediaBytes(paths[1], 10), [4, 5, 6]);
    },
  );

  for (final failImport in [false, true]) {
    test(
      'picker publishes selection before protected import completes: $failImport',
      () async {
        final file = await source('clip.mp4');
        final importer = _DelayedImport();
        final selected = Completer<PreparingMediaFile>();
        final picker = SdkMediaPicker(
          importer: importer,
          access: storage,
          pickFiles: (_) async => [_PickedFile(file)],
        );
        final picking = picker.pickMedia(
          kind: MediaPickerKind.media,
          maxBytes: 10,
          onPreparingFile: (pending) async {
            selected.complete(pending);
            await pending.canonicalPath;
          },
        );
        final pending = await selected.future;
        expect(pending.name, 'clip.mp4');
        expect(pending.size, 3);
        expect(importer.ready.isCompleted, false);
        if (failImport) {
          importer.ready.completeError(StateError('Import failed'));
          await expectLater(picking, throwsStateError);
          expect(await file.readAsBytes(), [1, 2, 3]);
        } else {
          importer.ready.complete('canonical');
          expect((await picking).single.path, 'canonical');
        }
      },
    );
  }
  PickedMediaSource provenance(File file, {bool owned = true}) =>
      PickedMediaSource(
        path: file.path,
        name: file.uri.pathSegments.last,
        ownership: owned
            ? PickedMediaOwnership.sdkTemporaryCopy
            : PickedMediaOwnership.externalOrUnknown,
      );
  Database database() {
    final db = sqlite3.open(
      '${temp.path}/store/${CanonicalDatabase.relativePath}',
    );
    CanonicalDatabase.configure(db, secrets.values[CanonicalDatabase.keyName]!);
    return db;
  }

  for (final extension in ['jpg', 'mp4', 'm4a', 'pdf']) {
    test(
      'picker $extension import retires only proven source, survives failed send/restart',
      () async {
        final file = await source('source.$extension');
        final canonical = await storage.importPickedMedia(provenance(file), 10);
        expect(await file.exists(), isFalse);
        // The downstream workflow may fail before publishing a message. The
        // durable recovery reference still protects the canonical bytes.
        await storage.dispose();
        await storage.init();
        final lease = (await storage.acquireMedia(canonical))!;
        expect(await File(lease.path).readAsBytes(), [1, 2, 3]);
        await lease.release();
        expect(await File(lease.path).exists(), isFalse);
        final db = database();
        expect(
          db
              .select(
                "SELECT count(*) n FROM media_references WHERE owner='_migration_recovery'",
              )
              .single['n'],
          1,
        );
        db.close();
      },
    );
  }

  test('historical recovery evidence cannot consume active picker quota', () async {
    final historical = await storage.saveMediaBytes(
      peerId: 'historical-owner',
      messageId: 'old',
      fileName: 'old.bin',
      bytes: Uint8List.fromList([7, 8, 9]),
    );
    final original = await File(historical).readAsBytes();
    final id = File(historical).uri.pathSegments.last.split('.').first;
    final db = database();
    try {
      // Model a large historical evidence set using metadata, without allocating
      // GiB of test data. New picker bytes still use real PLM1/SQLCipher crypto.
      db.execute('UPDATE media_objects SET size=? WHERE id=?', [
        CanonicalMediaStore.recoveryEvidenceLimit,
        id,
      ]);
      db.execute('BEGIN');
      for (var i = 0; i < 4096; i++) {
        db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
          '_migration_recovery',
          'picker:$i',
          id,
          '',
          'recovery_evidence',
        ]);
      }
      db.execute('COMMIT');
      final file = await source('new.jpg');
      final canonical = await storage.importPickedMedia(provenance(file), 10);
      expect(await file.exists(), isFalse);
      final lease = (await storage.acquireMedia(canonical))!;
      try {
        expect(await File(lease.path).readAsBytes(), [1, 2, 3]);
      } finally {
        await lease.release();
      }
      db.execute(
        'INSERT INTO chat_messages (peer_id,message_id,timestamp_ms,payload_json) VALUES (?,?,1,?)',
        [
          'peer',
          'new-message',
          jsonEncode({
            'localFilePath': storage.mediaPaths.encode(canonical),
            'fileName': 'new.jpg',
            'mimeType': 'image/jpeg',
          }),
        ],
      );
      await storage.cleanupPickedMedia();
      expect(
        db.select(
          "SELECT * FROM media_references WHERE owner='_migration_recovery' AND attachment GLOB 'sdk-picker-v1:*'",
        ),
        isEmpty,
      );
      expect(await File(historical).readAsBytes(), original);
      expect(
        db
            .select(
              "SELECT count(*) n FROM media_references WHERE owner='_migration_recovery' AND attachment GLOB 'picker:*'",
            )
            .single['n'],
        4096,
      );
      expect(
        db.select('SELECT size FROM media_objects WHERE id=?', [
          id,
        ]).single['size'],
        CanonicalMediaStore.recoveryEvidenceLimit,
      );
    } finally {
      db.execute('UPDATE media_objects SET size=3 WHERE id=?', [id]);
      db.close();
    }
  });

  test('active picker byte saturation preserves the new sole source', () async {
    final first = await source('first.jpg');
    final canonical = await storage.importPickedMedia(provenance(first), 10);
    final id = File(canonical).uri.pathSegments.last.split('.').first;
    final db = database();
    try {
      db.execute('UPDATE media_objects SET size=? WHERE id=?', [
        CanonicalMediaStore.recoveryEvidenceLimit,
        id,
      ]);
      final next = await source('next.jpg');
      await next.writeAsBytes([4, 5, 6]);
      await expectLater(
        storage.importPickedMedia(provenance(next), 10),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'guard',
            'Picker recovery evidence budget exceeded',
          ),
        ),
      );
      expect(await next.readAsBytes(), [4, 5, 6]);
    } finally {
      db.execute('UPDATE media_objects SET size=3 WHERE id=?', [id]);
      db.close();
    }
  });

  test(
    'picker reference saturation rejects new paths but permits same-path retry',
    () async {
      final first = await source('first.jpg');
      final canonical = await storage.importPickedMedia(provenance(first), 10);
      final id = File(canonical).uri.pathSegments.last.split('.').first;
      final db = database();
      try {
        db.execute('BEGIN');
        for (var i = 0; i < 4095; i++) {
          db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
            '_migration_recovery',
            'sdk-picker-v1:fixture-$i',
            id,
            '',
            'recovery_evidence',
          ]);
        }
        db.execute('COMMIT');
        final next = await source('next.jpg');
        await expectLater(
          storage.importPickedMedia(provenance(next), 10),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'guard',
              'Picker recovery reference limit reached',
            ),
          ),
        );
        expect(await next.readAsBytes(), [1, 2, 3]);
        await first.writeAsBytes([1, 2, 3]);
        expect(
          await storage.importPickedMedia(provenance(first), 10),
          canonical,
        );
        expect(await first.exists(), isFalse);
        expect(
          db
              .select(
                "SELECT count(*) n FROM media_references WHERE owner='_migration_recovery'",
              )
              .single['n'],
          4096,
        );
      } finally {
        db.close();
      }
    },
  );

  test(
    'both picker reference generations require live ownership for cleanup',
    () async {
      final file = await source();
      final canonical = await storage.importPickedMedia(provenance(file), 10);
      final id = File(canonical).uri.pathSegments.last.split('.').first;
      final db = database();
      try {
        db.execute('INSERT INTO media_references VALUES (?, ?, ?, ?, ?)', [
          '_migration_recovery',
          'picker:legacy',
          id,
          '',
          'recovery_evidence',
        ]);
        await storage.cleanupPickedMedia();
        expect(
          db.select(
            "SELECT * FROM media_references WHERE owner='_migration_recovery'",
          ),
          hasLength(2),
        );
        db.execute(
          'INSERT INTO chat_messages (peer_id,message_id,timestamp_ms,payload_json) VALUES (?,?,1,?)',
          [
            'peer',
            'message',
            jsonEncode({
              'localFilePath': storage.mediaPaths.encode(canonical),
              'fileName': 'source.jpg',
              'mimeType': 'image/jpeg',
            }),
          ],
        );
        await storage.cleanupPickedMedia();
        expect(
          db.select(
            "SELECT * FROM media_references WHERE owner='_migration_recovery'",
          ),
          isEmpty,
        );
        final lease = (await storage.acquireMedia(canonical))!;
        try {
          expect(await File(lease.path).readAsBytes(), [1, 2, 3]);
        } finally {
          await lease.release();
        }
      } finally {
        db.close();
      }
    },
  );

  test('external/unknown source remains untouched', () async {
    final file = await source();
    await storage.importPickedMedia(provenance(file, owned: false), 10);
    expect(await file.readAsBytes(), [1, 2, 3]);
  });

  test('failed/oversized import preserves sole source', () async {
    final file = await source();
    await expectLater(
      storage.importPickedMedia(provenance(file), 2),
      throwsFormatException,
    );
    expect(await file.readAsBytes(), [1, 2, 3]);
    final missing = File('${temp.path}/missing');
    await expectLater(
      storage.importPickedMedia(provenance(missing), 10),
      throwsA(isA<FileSystemException>()),
    );
  });

  test(
    'corrupt canonical duplicate cannot authorize source deletion',
    () async {
      final file = await source();
      final canonical = await storage.importPickedMedia(provenance(file), 10);
      await file.writeAsBytes([1, 2, 3]);
      final ciphertext = await File(canonical).readAsBytes();
      ciphertext[ciphertext.length - 1] ^= 1;
      await File(canonical).writeAsBytes(ciphertext);
      await expectLater(
        storage.importPickedMedia(provenance(file), 10),
        throwsA(anything),
      );
      expect(await file.readAsBytes(), [1, 2, 3]);
    },
  );

  for (final scenario in [
    'valid',
    'missing',
    'corrupt',
    'changed',
    'sole',
    'recent',
    'same-process',
    'unknown',
  ]) {
    test('bounded SDK restart recovery: $scenario', () async {
      final file = await source();
      final canonical = await storage.importPickedMedia(provenance(file), 10);
      await file.writeAsBytes(scenario == 'changed' ? [9, 8, 7] : [1, 2, 3]);
      final runtime = Directory('${temp.path}/peerlink-media-v1/runtime-crash')
        ..createSync(recursive: true);
      final marker = File('${runtime.path}/.lease')
        ..writeAsStringSync(
          jsonEncode({
            'version': 1,
            'pid': scenario == 'same-process' ? pid : -1,
          }),
        );
      if (scenario != 'recent') {
        marker.setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 1)),
        );
      }
      final db = database();
      db.execute(
        'INSERT OR REPLACE INTO media_picker_inventory VALUES (?, ?, ?)',
        [
          file.path,
          3,
          scenario == 'unknown' ? 'unknown' : 'sdk_v1:runtime-crash',
        ],
      );
      if (scenario == 'sole') {
        db.execute('DELETE FROM media_legacy_sources WHERE source=?', [
          file.path,
        ]);
      }
      db.close();
      if (scenario == 'missing') await File(canonical).delete();
      if (scenario == 'corrupt') await File(canonical).writeAsBytes([0]);
      await storage.dispose();
      await IOOverrides.runZoned(() async {
        await storage.init();
        await storage.dispose();
        await storage.init();
      }, getSystemTempDirectory: () => temp);
      expect(await file.exists(), scenario != 'valid');
      if (scenario != 'valid') {
        expect(
          await file.readAsBytes(),
          scenario == 'changed' ? [9, 8, 7] : [1, 2, 3],
        );
      }
    });
  }

  test('picker cancellation/error does not poison next operation', () async {
    var calls = 0;
    final picker = SdkMediaPicker(
      importer: storage,
      access: storage,
      pickFiles: (_) async {
        if (++calls == 1) throw StateError('synthetic picker error');
        return [];
      },
    );
    await expectLater(
      picker.pickMedia(kind: MediaPickerKind.image, maxBytes: 10),
      throwsStateError,
    );
    expect(
      await picker.pickMedia(kind: MediaPickerKind.image, maxBytes: 10),
      isEmpty,
    );
  });

  test(
    'picker preparation signal spans secure import and clears on failure',
    () async {
      final file = await source();
      final phases = <bool>[];
      final picker = SdkMediaPicker(
        importer: storage,
        access: storage,
        pickFiles: (_) async => [_PickedFile(file)],
      );
      await picker.pickMedia(
        kind: MediaPickerKind.media,
        maxBytes: 10,
        onPreparationChanged: phases.add,
      );
      expect(phases, [true, false]);
      phases.clear();
      await expectLater(
        picker.pickMedia(
          kind: MediaPickerKind.media,
          maxBytes: 1,
          onPreparationChanged: phases.add,
        ),
        throwsFormatException,
      );
      expect(phases, [true, false]);
    },
  );

  test(
    'concurrent picker handoffs serialize; share release preserves grace copy',
    () async {
      final file = await source();
      final gate = Completer<void>();
      var calls = 0;
      final types = <FileType>[];
      final picker = SdkMediaPicker(
        importer: storage,
        access: storage,
        pickFiles: (type) async {
          types.add(type);
          if (++calls == 1) await gate.future;
          return [_PickedFile(file)];
        },
      );
      final first = picker.pickMedia(kind: MediaPickerKind.image, maxBytes: 10);
      final second = picker.pickMedia(
        kind: MediaPickerKind.document,
        maxBytes: 10,
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      gate.complete();
      final picked = (await first).single;
      final share = (await storage.acquireSharedMedia(picked.path))!;
      final nested = (await storage.acquireMedia(share.path))!;
      expect(await picked.readAsBytes(), [1, 2, 3]);
      expect((await second).single.path, picked.path);
      await share
          .release(); // success/cancel/error all enter this same finally path.
      await nested.release();
      expect(await File(share.path).readAsBytes(), [1, 2, 3]);
      expect(types, [FileType.image, FileType.any]);
      expect(await file.readAsBytes(), [1, 2, 3]);
    },
  );

  test('shutdown preserves sole writable and unknown crash stage', () async {
    final capture = await storage.createWritableMedia(extension: '.m4a');
    await File(capture.path).writeAsBytes([4, 5, 6]);
    final stage = File('${File(capture.path).parent.path}/interrupted.stage')
      ..writeAsBytesSync([7, 8]);
    await storage.dispose();
    expect(await File(capture.path).readAsBytes(), [4, 5, 6]);
    expect(await stage.readAsBytes(), [7, 8]);
    await capture
        .release(); // Explicit cancellation still owns its writable file.
    await stage.delete();
  });
}
