// SPDX-License-Identifier: MPL-2.0
// Disposable Simulator only. Uses real composition/storage/identity/native APIs.
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:peerlink/app/composition/app_composition_root.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/security/existing_identity_key_store.dart';
import 'package:peerlink/features/chat/infrastructure/chat_database.dart';
import 'package:peerlink/features/chat/infrastructure/chat_summary_store.dart';
import 'package:peerlink/core/notification/app_badge_service.dart';

String digest(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kDebugMode ||
      !Platform.isIOS ||
      !const bool.fromEnvironment('PEERLINK_SIMULATOR_STORAGE_TEST')) {
    throw StateError('Disposable Debug Simulator fixture only');
  }
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Synthetic storage check'))),
    ),
  );
  final support = await getApplicationSupportDirectory();
  final evidence = File(
    '${support.parent.parent.path}/tmp/tangash-analyze-result.json',
  );
  final baseline = File(
    '${support.parent.parent.path}/tmp/tangash-analyze-baseline.json',
  );
  var check = 'bootstrap';
  try {
    final base = await AppCompositionRoot().createBaseDependencies();
    final storage = base.storage;
    const shared = bool.fromEnvironment('PEERLINK_PRODUCTION_SHARED_STORAGE');
    if (!shared && !await baseline.exists()) {
      await storage.getContacts().put('synthetic-peer', {
        'peerId': 'synthetic-peer',
        'name': 'Synthetic',
      });
      await storage.getGroupMeta().put('synthetic-group', {
        'name': 'Synthetic group',
      });
      for (var version = 1; version <= 2; version++) {
        await storage.getGroupKeys().putAll({
          'peerlink.group_key.v2.synthetic-group': base64Encode(
            List.filled(32, version),
          ),
          'peerlink.group_key_version.v2.synthetic-group': version,
        });
      }
      final media = await storage.saveMediaBytes(
        peerId: 'synthetic-peer',
        messageId: 'synthetic-media',
        fileName: 'fixture.bin',
        bytes: List.generate(4096, (i) => i % 251),
      );
      await ChatDatabaseService.runWithRecovery((database) async {
        await database.upsertChatSummary('synthetic-peer', {
          'name': 'Synthetic',
          'unreadCount': 1,
        });
        await database.upsertMessage({
          'id': 'synthetic-media',
          'peerId': 'synthetic-peer',
          'text': 'Synthetic only',
          'timestamp': '2026-10-27T00:00:00Z',
          'incoming': true,
          'isRead': false,
          'filePath': media,
        });
      }, operation: 'synthetic fixture seed');
      await storage.getSettings().put(
        'synthetic_media',
        storage.mediaPaths.encode(media),
      );
      // Match a real foreground owner after fixture insertion: the initial
      // composition synchronized the badge before the fixture had any unread.
      await AppBadgeService(
        storage: storage,
        loadUnreadMessagesCount:
            const ChatDatabaseSummaryStore().unreadMessagesCount,
      ).syncFromStorage();
      await AppFileLogger.instance.initialize();
    }
    check = 'snapshot';
    final snapshot = await inspect(storage);
    await File(
      '${support.parent.parent.path}/tmp/tangash-analyze-observed.json',
    ).writeAsString(jsonEncode(snapshot), flush: true);
    if (!shared) {
      await baseline.writeAsString(jsonEncode(snapshot), flush: true);
    } else if (await baseline.exists()) {
      final previous = jsonDecode(await baseline.readAsString()) as Map;
      for (final field in [
        'identity',
        'database_key',
        'media_key',
        'tables',
        'media',
      ]) {
        if (jsonEncode(previous[field]) != jsonEncode(snapshot[field])) {
          check = 'continuity_$field';
          throw StateError('Synthetic continuity mismatch');
        }
      }
    }
    await base.dispose();
    await AppFileLogger.instance.dispose();
    await evidence.writeAsString(
      jsonEncode({
        'result': 'PASS',
        'shared': shared,
        'continuity': await baseline.exists(),
        ...snapshot,
      }),
      flush: true,
    );
    runApp(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('Storage check PASS'))),
      ),
    );
  } catch (error) {
    await evidence.writeAsString(
      jsonEncode({
        'result': 'FAIL',
        'check': check,
        'reason': classifyDiagnosticError(error).name,
        if (error is DiagnosticOperationFailure)
          'diagnostic': error.diagnosticDetails?.supportText,
      }),
      flush: true,
    );
    runApp(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('Storage check FAIL'))),
      ),
    );
  }
}

Future<Map<String, Object?>> inspect(StorageService storage) async {
  final root = Directory(storage.mediaPaths.mediaRoot).parent;
  final key = (await storage.secretStore.read(CanonicalDatabase.keyName))!;
  final db = sqlite3.open('${root.path}/${CanonicalDatabase.relativePath}');
  try {
    CanonicalDatabase.configure(db, key);
    if (db.select('PRAGMA integrity_check').single.values.single != 'ok' ||
        db.select('PRAGMA cipher_integrity_check').isNotEmpty ||
        db.select('PRAGMA foreign_key_check').isNotEmpty) {
      throw StateError('Synthetic SQLCipher integrity failure');
    }
    final tables = <String, String>{};
    final existing = db
        .select("SELECT name FROM sqlite_master WHERE type='table'")
        .map((r) => r['name'])
        .toSet();
    for (final name in [
      'chat_messages',
      'chat_summaries',
      'application_state_nodes',
      'group_key_history',
      'group_key_current',
      'media_objects',
      'media_references',
    ]) {
      if (!existing.contains(name)) throw StateError('Synthetic table missing');
      final rows =
          db
              .select('SELECT * FROM "$name"')
              .map((r) => jsonEncode(Map.of(r)))
              .toList()
            ..sort();
      tables[name] = digest(rows);
    }
    final identity = <String, String>{};
    for (final name in ExistingIdentityKeyStore.requiredKeys) {
      final value = await storage.secretStore.read(name);
      if (value == null) throw StateError('Synthetic identity missing');
      // Account projections may refresh timestamps; stable account IDs matter.
      identity[name] = digest(
        name.contains('account')
            ? (jsonDecode(value) as Map)['accountId']
            : value,
      );
    }
    final media = storage.getSettings().get('synthetic_media') as String?;
    final shared = existing.contains('canonical_shared_relocation')
        ? db
              .select(
                'SELECT phase FROM canonical_shared_relocation WHERE id=1',
              )
              .single['phase']
        : null;
    return {
      'identity': identity,
      'database_key': digest(key),
      'media_key': digest(
        await storage.secretStore.read('peerlink.media.key.v1'),
      ),
      'tables': tables,
      'media': media == null
          ? null
          : digest(await storage.readMediaBytes(media, 8192)),
      'sqlcipher': 'PASS',
      'relocation': shared,
      'shared_root': root.path.contains('/Shared/AppGroup/'),
      'messages': db
          .select('SELECT COUNT(*) AS n FROM chat_messages')
          .single['n'],
      'group_history': db
          .select('SELECT COUNT(*) AS n FROM group_key_history')
          .single['n'],
    };
  } finally {
    db.close();
  }
}
