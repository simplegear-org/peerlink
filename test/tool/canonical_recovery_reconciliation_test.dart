// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/core/runtime/application_persistence.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_storage_migration.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';
import 'package:peerlink/core/runtime/group_key_promotion.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/secret_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/media/infrastructure/canonical_media_store.dart';
import '../../tool/canonical_recovery_reconciliation.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory sandbox, root;
  late _Secrets secrets;
  late String key;
  late DiagnosticContext context;
  final lines = <String>[];
  const paths = [
    'database/recovery/source-0.sqlite',
    'database/recovery/source-6.sqlite',
    'database/rollback-recovery-v1/files.sqlite',
  ];
  final mediaBytes = Uint8List.fromList(utf8.encode('PRIVATE_MEDIA_CANARY'));
  Future<Directory> temporary() =>
      Directory('${sandbox.path}/runtime').create(recursive: true);
  Database open(String relative) {
    final db = sqlite3.open('${root.path}/$relative');
    CanonicalDatabase.configure(db, key);
    return db;
  }

  Map<String, dynamic> message(String id, {String? media}) => {
    'peerId': 'fixture',
    'id': id,
    'timestamp': '2026-10-28T00:00:00.000Z',
    'text': 'PRIVATE_MESSAGE_CANARY_$id',
    'localFilePath': ?media,
  };
  Database snapshot(
    String relative,
    List<Map<String, dynamic>> messages, {
    bool encrypt = true,
  }) {
    File('${root.path}/$relative').parent.createSync(recursive: true);
    final db = sqlite3.open('${root.path}/$relative');
    if (encrypt) CanonicalDatabase.configure(db, key);
    db.execute(
      'CREATE TABLE chat_messages(id INTEGER PRIMARY KEY,peer_id TEXT,message_id TEXT,timestamp_ms INTEGER,payload_json TEXT)',
    );
    db.execute('CREATE TABLE chat_summaries(peer_id TEXT,name TEXT)');
    db.execute("INSERT INTO chat_summaries VALUES('fixture','old name')");
    for (final m in messages) {
      db.execute(
        'INSERT INTO chat_messages(peer_id,message_id,timestamp_ms,payload_json) VALUES(?,?,?,?)',
        [
          m['peerId'],
          m['id'],
          DateTime.utc(2026, 10, 28).millisecondsSinceEpoch,
          jsonEncode(m),
        ],
      );
    }
    return db;
  }

  Future<void> prepare({
    bool stateConflict = false,
    bool mediaMissing = false,
    bool provenance = true,
    bool ownerIndex = true,
  }) async {
    secrets = _Secrets();
    final storage = StorageService(
      secretStore: secrets,
      rootDirectoryResolver: () async => root,
      prepareMediaTemporary: temporary,
      nativeMediaCrypto: false,
    );
    await storage.init();
    await storage.getSettings().put('test-setting', 'current');
    await ChatDatabaseService.instance.upsertMessage(message('current'));
    await storage.dispose();
    key = secrets.values[CanonicalDatabase.keyName]!;
    await ApplicationPersistence.initialize(
      directory: Directory('${root.path}/secure_storage'),
    );
    final media = CanonicalMediaStore(
      root: root,
      databasePath: '${root.path}/${CanonicalDatabase.relativePath}',
      databaseKey: key,
      secrets: secrets,
      nativeCrypto: false,
      prepareTemporaryBase: temporary,
    );
    await media.initialize(foreground: false);
    late String object;
    try {
      object = await media.saveAuthenticatedBytes(
        peerId: 'fixture',
        messageId: 'media',
        fileName: 'image',
        bytes: mediaBytes,
      );
    } finally {
      await media.dispose();
    }
    final db = open(CanonicalDatabase.relativePath);
    if (provenance) {
      db.execute('INSERT INTO media_legacy_sources VALUES(?,?,1)', [
        '/legacy/media/fixture/image',
        object.split('/').last.replaceFirst('.plm', ''),
      ]);
    }
    if (!ownerIndex) db.execute("UPDATE media_objects SET attachment='other'");
    db.close();
    snapshot(paths[0], [
      message('extra'),
      message(
        'media',
        media: mediaMissing
            ? 'media:v1:fixture/missing'
            : 'media:v1:fixture/image',
      ),
    ]).close();
    snapshot(paths[1], [
      {...message('current'), 'text': 'STALE_CANARY'},
    ]).close();
    snapshot('fixture-legacy.sqlite', [
      message('rollback'),
    ], encrypt: false).close();
    File('${root.path}/${paths[2]}').parent.createSync(recursive: true);
    final archive = open(paths[2]);
    archive.execute('CREATE TABLE recovery_phase(phase TEXT)');
    archive.execute("INSERT INTO recovery_phase VALUES('complete')");
    archive.execute(
      'CREATE TABLE recovery_files(path TEXT,size INTEGER,digest TEXT,secret_slot TEXT,bytes BLOB,cleaned INTEGER)',
    );
    final legacy = File('${root.path}/fixture-legacy.sqlite');
    final bytes = legacy.readAsBytesSync();
    archive.execute('INSERT INTO recovery_files VALUES(?,?,?,?,?,1)', [
      'sqlite/peerlink_chat.sqlite',
      bytes.length,
      sha256.convert(bytes).toString(),
      null,
      bytes,
    ]);
    archive.execute('INSERT INTO recovery_files VALUES(?,?,?,?,?,1)', [
      'media/fixture/image',
      mediaBytes.length,
      sha256.convert(mediaBytes).toString(),
      null,
      mediaBytes,
    ]);
    final historical = utf8.encode('"historical-secret"');
    secrets.values['archive-slot.0'] = base64Encode(historical);
    secrets.values['peerlink.identity.example'] = stateConflict
        ? '"current-secret"'
        : '"historical-secret"';
    archive.execute('INSERT INTO recovery_files VALUES(?,?,?,?,?,1)', [
      'secure_storage/peerlink.identity.example.json',
      historical.length,
      sha256.convert(historical).toString(),
      'archive-slot',
      null,
    ]);
    archive.close();
    legacy.deleteSync();
  }

  CanonicalRecoveryReconciliation recovery() => CanonicalRecoveryReconciliation(
    root: root,
    key: key,
    secrets: secrets,
    diagnostic: context,
    nativeCrypto: false,
    prepareTemporaryBase: temporary,
  );
  setUp(() async {
    sandbox = Directory(
      (await Directory.systemTemp.createTemp(
        'archive-reconcile-',
      )).resolveSymbolicLinksSync(),
    );
    root = Directory('${sandbox.path}/root');
    lines.clear();
    context = DiagnosticLogger(
      console: (_) {},
      file: lines.add,
      enabled: (_) => true,
    ).context();
  });
  tearDown(() async {
    await ChatDatabaseService.resetForTesting();
    ApplicationPersistence.resetForTesting();
    await sandbox.delete(recursive: true);
  });

  test(
    'operator crypto registration enables native channel without provider replacement',
    () async {
      await prepare();
      final before = Cryptography.instance;
      final native = CanonicalRecoveryReconciliation(
        root: root,
        key: key,
        secrets: secrets,
        diagnostic: context,
        nativeCrypto: true,
        prepareTemporaryBase: temporary,
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('cryptography_flutter');
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'decrypt');
        calls++;
        final a = call.arguments as Map;
        final plain = await AesGcm.with256bits().decrypt(
          SecretBox(
            a['data'] as Uint8List,
            nonce: a['nonce'] as Uint8List,
            mac: Mac(a['mac'] as Uint8List),
          ),
          secretKey: SecretKey(a['key'] as Uint8List),
          aad: a['aad'] as Uint8List,
        );
        return {'clearText': Uint8List.fromList(plain)};
      });
      try {
        expect(FlutterCryptography.isPluginPresent, false);
        await expectLater(
          native.run(<String, Object>{}),
          throwsA(
            predicate(
              (Object error) =>
                  error is DiagnosticFailure &&
                  error.diagnosticReason ==
                      DiagnosticReason.nativeRuntimeUnavailable,
            ),
          ),
        );
        expect(calls, 0);
        FlutterCryptography.registerWith();
        expect(identical(before, Cryptography.instance), true);
        final report = <String, Object>{};
        await native.run(report);
        expect(report['archive_cleanup'], 'PASS');
        expect(calls, greaterThan(0));
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test(
    'union verifies PLM1, preserves current payload and retires only proven archives',
    () async {
      await prepare();
      final keys = Map.of(secrets.values);
      final report = <String, Object>{};
      await recovery().run(report);
      expect(report['imported_messages'], 3);
      expect(report['canonical_messages_after'], 4);
      expect(report['all_source_messages_present'], true);
      expect(report['archive_cleanup'], 'PASS');
      for (final path in paths) {
        expect(File('${root.path}/$path').existsSync(), false);
      }
      expect(secrets.values, keys);
      final db = open(CanonicalDatabase.relativePath);
      try {
        expect(
          jsonDecode(
            db
                    .select(
                      "SELECT payload_json FROM chat_messages WHERE message_id='current'",
                    )
                    .single['payload_json']
                as String,
          )['text'],
          'PRIVATE_MESSAGE_CANARY_current',
        );
        expect(
          jsonDecode(
            db
                    .select(
                      "SELECT payload_json FROM chat_messages WHERE message_id='media'",
                    )
                    .single['payload_json']
                as String,
          )['localFilePath'],
          startsWith('media:v2:'),
        );
        expect(
          db.select(
            'SELECT * FROM message_attachments WHERE media_id IS NOT NULL',
          ),
          hasLength(1),
        );
        expect(
          db.select(
            "SELECT * FROM canonical_archive_cleanup WHERE phase='deleted'",
          ),
          hasLength(3),
        );
      } finally {
        db.close();
      }
      expect(lines.join(), isNot(contains('PRIVATE')));
      expect(lines.join(), isNot(contains('archive-slot')));
      expect(lines.join(), isNot(contains(root.path)));
    },
  );
  test(
    'unaccounted historical state retains rollback; proven message snapshots retire and replay adds nothing',
    () async {
      await prepare(stateConflict: true);
      final before = {
        for (final p in paths) p: File('${root.path}/$p').readAsBytesSync(),
      };
      for (final imported in [3, 0]) {
        final report = <String, Object>{};
        await recovery().run(report);
        expect(report['imported_messages'], imported);
        expect(report['archive_cleanup'], 'DEFERRED');
        expect(report['unaccounted_state_files'], 1);
        expect(
          File('${root.path}/${paths[2]}').readAsBytesSync(),
          before[paths[2]],
        );
        for (final p in paths.take(2)) {
          expect(File('${root.path}/$p').existsSync(), false);
        }
      }
      expect(lines.join(), contains('recovery_secret_unaccounted'));
    },
  );
  test(
    'unavailable historical media preserves original locator while restoring message rows',
    () async {
      await prepare(mediaMissing: true, ownerIndex: false);
      final report = <String, Object>{};
      await recovery().run(report);
      expect(report['imported_messages'], 3);
      expect(report['media_availability'], 'DEFERRED');
      final db = open(CanonicalDatabase.relativePath);
      try {
        expect(db.select('SELECT * FROM chat_messages'), hasLength(4));
        expect(
          jsonDecode(
            db
                    .select(
                      "SELECT payload_json FROM chat_messages WHERE message_id='media'",
                    )
                    .single['payload_json']
                as String,
          )['localFilePath'],
          'media:v1:fixture/missing',
        );
      } finally {
        db.close();
      }
      expect(report['archive_cleanup'], 'PASS');
      expect(lines.join(), contains('recovery_media_unavailable'));
    },
  );

  test(
    'exact owner attachment recovers when legacy provenance is absent',
    () async {
      await prepare(provenance: false);
      final report = <String, Object>{};
      await recovery().run(report);
      expect(report['archive_cleanup'], 'PASS');
      expect((report['media_recovery'] as Map)['owner_index'], 1);
    },
  );

  test(
    'authenticated rollback bytes recover when both canonical indexes are absent',
    () async {
      await prepare(provenance: false, ownerIndex: false);
      final report = <String, Object>{};
      await recovery().run(report);
      expect(report['archive_cleanup'], 'PASS');
      expect((report['media_recovery'] as Map)['archive_bytes'], 1);
    },
  );

  test('failed destination proof never unlinks any source', () async {
    await prepare();
    final before = {
      for (final path in paths)
        path: File('${root.path}/$path').readAsBytesSync(),
    };
    final owner = CanonicalStorageMigration(
      root: root,
      key: key,
      secrets: secrets,
      historicalRoots: const [],
      diagnosticContext: context,
    );
    await expectLater(
      owner.retireAuditedRecoveryArchives(
        relativePaths: paths,
        verifyRecoveredData: () async => throw CanonicalRelocationFailure(
          DiagnosticReason.integrityMismatch,
        ),
      ),
      throwsStateError,
    );
    for (final path in paths) {
      expect(File('${root.path}/$path').readAsBytesSync(), before[path]);
    }
  });

  test(
    'recovery imports authenticated archive media above ordinary 8 MiB cap',
    () async {
      await prepare();
      final media = CanonicalMediaStore(
        root: root,
        databasePath: '${root.path}/${CanonicalDatabase.relativePath}',
        databaseKey: key,
        secrets: secrets,
        nativeCrypto: false,
        prepareTemporaryBase: temporary,
      );
      await media.initialize(foreground: false);
      try {
        final bytes = Uint8List(9 * 1024 * 1024)..[0] = 17;
        await expectLater(
          media.saveAuthenticatedBytes(
            peerId: 'fixture',
            messageId: 'large',
            fileName: 'video',
            bytes: bytes,
          ),
          throwsFormatException,
        );
        final path = await media.saveAuthenticatedRecoveryBytes(
          peerId: 'fixture',
          messageId: 'large',
          fileName: 'video',
          bytes: bytes,
          expectedDigest: sha256.convert(bytes).toString(),
        );
        expect(await File(path).exists(), true);
        await expectLater(
          media.saveAuthenticatedRecoveryBytes(
            peerId: 'fixture',
            messageId: 'bad',
            fileName: 'video',
            bytes: bytes,
            expectedDigest: 'invalid',
          ),
          throwsStateError,
        );
      } finally {
        await media.dispose();
      }
    },
  );

  test('source mutation during proof blocks all archive unlinks', () async {
    await prepare();
    final owner = CanonicalStorageMigration(
      root: root,
      key: key,
      secrets: secrets,
      historicalRoots: const [],
      diagnosticContext: context,
    );
    await expectLater(
      owner.retireAuditedRecoveryArchives(
        relativePaths: paths,
        verifyRecoveredData: () async {
          final db = open(paths[0]);
          try {
            db.execute("UPDATE chat_messages SET payload_json='{}'");
          } finally {
            db.close();
          }
        },
      ),
      throwsStateError,
    );
    for (final path in paths) {
      expect(File('${root.path}/$path').existsSync(), true);
    }
    expect(lines.join(), contains('integrity_mismatch'));
  });

  test(
    'explicit retirement keeps current configuration and rejects live orphan references',
    () async {
      await prepare();
      final archive = open(paths[2]);
      final historical = utf8.encode(
        jsonEncode({'test-setting': 'historical'}),
      );
      secrets.values['archive-slot.0'] = base64Encode(historical);
      archive.execute(
        "UPDATE recovery_files SET path=?,size=?,digest=? WHERE secret_slot IS NOT NULL",
        [
          'secure_storage/peerlink.settings.json',
          historical.length,
          sha256.convert(historical).toString(),
        ],
      );
      final orphan = Uint8List.fromList([4, 5, 6, 7]);
      archive.execute('INSERT INTO recovery_files VALUES(?,?,?,?,?,1)', [
        'media/_avatars/obsolete.jpg',
        orphan.length,
        sha256.convert(orphan).toString(),
        null,
        orphan,
      ]);
      archive.close();
      final report = <String, Object>{};
      await recovery().run(report);
      expect(report['archive_cleanup'], 'PASS');
      expect(report['obsolete_state_files'], 1);
      expect(report['unreferenced_archived_media_files'], 1);
      final state = CanonicalApplicationState();
      await state.openCanonical(
        legacyDirectory: Directory('${root.path}/secure_storage'),
        databasePath: '${root.path}/${CanonicalDatabase.relativePath}',
        encryptionKey: key,
        foreground: false,
      );
      try {
        expect(
          jsonDecode(
            (await state.readBox('peerlink.settings'))!,
          )['test-setting'],
          'current',
        );
      } finally {
        state.close();
      }
    },
  );

  test(
    'archive group proof uses immutable history without replacing current pair',
    () async {
      await prepare();
      final store = CanonicalGroupKeyStore(
        '${root.path}/${CanonicalDatabase.relativePath}',
        key,
      );
      final first = base64Encode(List.filled(32, 1)),
          second = base64Encode(List.filled(32, 2));
      await store.write({
        '${CanonicalGroupKeyStore.keyPrefix}g': first,
        '${CanonicalGroupKeyStore.versionPrefix}g': 1,
      }, null);
      await store.write({
        '${CanonicalGroupKeyStore.keyPrefix}g': second,
        '${CanonicalGroupKeyStore.versionPrefix}g': 2,
      }, null);
      final proof = GroupKeyPromotion(store, secrets);
      expect(
        await proof.containsArchiveAggregate(
          jsonEncode({
            '${CanonicalGroupKeyStore.keyPrefix}g': first,
            '${CanonicalGroupKeyStore.versionPrefix}g': 1,
          }),
        ),
        true,
      );
      expect(
        await proof.containsArchiveAggregate(
          jsonEncode({
            GroupKeyPromotion.legacyVersions: {'g': 1},
          }),
        ),
        false,
      );
      expect((await store.readCurrent('g'))!.version, 2);
    },
  );

  test(
    'Calls owner imports missing history before retiring rollback archive',
    () async {
      await prepare();
      final oldCall = {
        'id': 'old-call',
        'peerId': 'fixture',
        'contactName': 'PRIVATE_CALL_CANARY',
        'direction': 'incoming',
        'status': 'missed',
        'startedAt': '2026-10-14T00:00:00.000Z',
        'endedAt': '2026-10-14T00:01:00.000Z',
        'durationSeconds': 60,
      };
      final bytes = utf8.encode(
        jsonEncode({
          'items': [oldCall],
        }),
      );
      secrets.values['archive-slot.0'] = base64Encode(bytes);
      final archive = open(paths[2]);
      archive.execute(
        'UPDATE recovery_files SET path=?,size=?,digest=? WHERE secret_slot IS NOT NULL',
        [
          'secure_storage/peerlink.calls.json',
          bytes.length,
          sha256.convert(bytes).toString(),
        ],
      );
      archive.close();
      final report = <String, Object>{};
      await recovery().run(report);
      expect(report['archive_cleanup'], 'PASS');
      expect(report['imported_call_records'], 1);
      final state = CanonicalApplicationState();
      await state.openCanonical(
        legacyDirectory: Directory('${root.path}/secure_storage'),
        databasePath: '${root.path}/${CanonicalDatabase.relativePath}',
        encryptionKey: key,
        foreground: false,
      );
      try {
        expect(
          (jsonDecode((await state.readBox('peerlink.calls'))!)['items']
                  as List)
              .single['id'],
          'old-call',
        );
        expect(
          jsonDecode(
            (await state.readBox('peerlink.settings'))!,
          )['peerlink.calls.missed_seen_ids'],
          ['old-call'],
        );
      } finally {
        state.close();
      }
      expect(lines.join(), isNot(contains('PRIVATE_CALL_CANARY')));
    },
  );
}
