// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show RootIsolateToken, DartPluginRegistrant;
import 'package:flutter/services.dart'
    show
        BackgroundIsolateBinaryMessenger,
        MissingPluginException,
        PlatformException;
import 'package:sqlite3/sqlite3.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography_flutter/cryptography_flutter.dart'
    show FlutterCryptography;
import '../../../core/runtime/application_persistence.dart';
import '../../../core/platform/storage_filesystem_protection.dart';
import '../../../core/runtime/app_file_logger.dart';
import '../../../core/runtime/structured_diagnostic.dart';
import '../../../core/runtime/canonical_database.dart';
import '../../../core/runtime/media_path_codec.dart';
import '../../../core/runtime/storage_service_paths.dart';
import '../../../core/runtime/storage_migration_progress.dart';
import '../../../core/security/secret_store.dart';
import '../application/local_media_access.dart';
import '../application/bounded_media_storage.dart';
import '../application/media_picker_access.dart';
import 'encrypted_media_format.dart';

part 'canonical_media_attestation.dart';
part 'canonical_media_recovery.dart';

/// One StorageService lifetime. SQLCipher owns metadata; disk owns opaque bytes.
class CanonicalMediaStore
    implements
        LocalMediaAccess,
        ManagedMediaTemporaryAccess,
        PickedMediaImport,
        SharedMediaAccess,
        BoundedMediaStorage {
  CanonicalMediaStore({
    required this.root,
    required this.databasePath,
    required this.databaseKey,
    required this.secrets,
    this.prepareTemporaryBase,
    this.nativeCrypto = true,
    this.deferMigrationCleanup = false,
    this.historicalRoots = const [],
    this.onMigrationProgress,
    this.onMigrationCheckpoint,
    this.capturePreparationFailures = false,
  });
  final bool capturePreparationFailures;
  final void Function(StorageMigrationProgress)? onMigrationProgress;
  final void Function(String)? onMigrationCheckpoint;
  final Directory root;
  final String databasePath;
  final String? databaseKey;
  final SecretStore secrets;
  final Future<Directory> Function()? prepareTemporaryBase;
  final bool nativeCrypto;
  bool deferMigrationCleanup;
  final List<Directory> historicalRoots;
  static const keyName = 'peerlink.media.key.v1';
  static const temporaryLifetime = Duration(minutes: 30);
  static const recoveryEvidenceLimit = 2 * 1024 * 1024 * 1024;
  List<int>? _key;
  Directory? _temporary;
  final Map<String, Future<String?>> _opening = {};
  final Map<String, Timer> _expiry = {};
  final Map<String, int> _pins = {};
  final Set<String> _unleased = {};
  final Map<String, Future<void>> _retiring = {};
  final Map<String, int> _cleanupFailures = {};
  RandomAccessFile? _runtimeLock;
  final Set<Future<Object?>> _operations = {};
  bool _closed = false;
  int _waitingOpens = 0;
  Timer? _heartbeat;
  MediaPathCodec get paths => MediaPathCodec('${root.path}/media');

  Database _database() {
    final db = sqlite3.open(databasePath, mode: OpenMode.readWrite);
    try {
      if (databaseKey != null) CanonicalDatabase.configure(db, databaseKey!);
      db.execute('PRAGMA busy_timeout=0');
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  Future<T> _locked<T>(
    Future<T> Function(Database) action, {
    bool finishing = false,
  }) async {
    if (_closed && !finishing) throw StateError('Media store closed');
    final operation = ApplicationPersistence.withMutationLock(
      'canonical_media',
      () async {
        final db = _database();
        try {
          return await action(db);
        } finally {
          db.close();
        }
      },
    );
    _operations.add(operation);
    try {
      return await operation;
    } finally {
      _operations.remove(operation);
    }
  }

  Future<T> _track<T>(Future<T> operation) async {
    _operations.add(operation);
    try {
      return await operation;
    } finally {
      _operations.remove(operation);
    }
  }

  Future<void> initialize({
    required bool foreground,
    bool recoverRuntime = false,
  }) => _locked((db) async {
    var encoded = await AppFileLogger.context.trace(
      DiagnosticEventCode.storageAdmission,
      DiagnosticComponent.storage,
      DiagnosticStage.keychain,
      () => secrets.read(keyName),
      checkpoint: DiagnosticCheckpoint.mediaBootstrapKey,
      captureFailure: capturePreparationFailures,
    );
    final objects = Directory('${root.path}/media/objects');
    if (encoded == null) {
      final hasIndex = db
          .select(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='media_versions'",
          )
          .isNotEmpty;
      if (!foreground ||
          hasIndex ||
          (await objects.exists() && !await objects.list().isEmpty)) {
        throw StateError('Canonical media key unavailable');
      }
      encoded = base64Encode(
        List.generate(32, (_) => Random.secure().nextInt(256)),
      );
      await _preparationStep(
        DiagnosticCheckpoint.mediaBootstrapKeyWrite,
        () async {
          await secrets.write(keyName, encoded!);
          if (await secrets.read(keyName) != encoded) {
            throw StateError('Media key validation failed');
          }
        },
      );
    }
    final key = base64Decode(encoded);
    if (key.length != 32) throw StateError('Invalid media key');
    _key = key;
    if (foreground) {
      db.execute(
        'CREATE TABLE IF NOT EXISTS media_objects ('
        'id TEXT PRIMARY KEY, owner TEXT NOT NULL, attachment TEXT NOT NULL, '
        'filename TEXT NOT NULL, size INTEGER NOT NULL, digest TEXT NOT NULL, '
        'version INTEGER NOT NULL)',
      );
      db.execute(
        'CREATE TABLE IF NOT EXISTS media_legacy_sources ('
        'source TEXT PRIMARY KEY, object_id TEXT NOT NULL, cleaned INTEGER NOT NULL DEFAULT 0)',
      );
      db.execute(
        'CREATE TABLE IF NOT EXISTS media_versions (owner TEXT PRIMARY KEY, version INTEGER NOT NULL)',
      );
      await _beginWrite(db);
      try {
        _prepareReferenceSchema(db);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      db.execute(
        'CREATE TABLE IF NOT EXISTS media_picker_inventory ('
        'source TEXT PRIMARY KEY, size INTEGER NOT NULL, state TEXT NOT NULL)',
      );
      _prepareAvatarSchema(db);
      await objects.create(recursive: true);
      await _prepareTemporaryRuntime();
      while (await _collectGarbage(db, uncommittedOnly: true) > 0) {
        await Future<void>.delayed(Duration.zero);
      }
      await _preparationStep(
        DiagnosticCheckpoint.mediaLegacyMigration,
        () => _migrate(db),
      );
      onMigrationProgress?.call(
        const StorageMigrationProgress(StorageMigrationStage.transfer),
      );
      await _preparationStep(
        DiagnosticCheckpoint.mediaEmbeddedAvatars,
        () => _migrateEmbeddedAvatars(db),
      );
      await _preparationStep(
        DiagnosticCheckpoint.mediaEmbeddedMessages,
        () => _migrateEmbeddedMessages(db),
      );
      await _preparationStep(
        DiagnosticCheckpoint.mediaPickerMigration,
        () => _migratePickedImages(db),
      );
      await _preparationStep(DiagnosticCheckpoint.mediaReferences, () async {
        await _rebuildAttachments(db);
        await _rebuildAvatars(db);
      });
      // Resume pending picker deletions only after durable attachment refs exist.
      for (final row in db.select(
        "SELECT source, object_id FROM media_legacy_sources WHERE cleaned=0 "
        "AND instr(source, '/Documents/picked_images/')>0",
      )) {
        await _cleanupSource(
          db,
          row['source'] as String,
          row['object_id'] as String,
          verifiedPickerMigration: true,
        );
      }
      await _drainGarbage(db);
      await _deduplicateHistoricalObjects(db);
      await _rebuildAttachments(db);
      await _rebuildAvatars(db);
      await _drainGarbage(db);
      db.execute("INSERT OR REPLACE INTO media_versions VALUES ('objects', 4)");
    } else {
      await AppFileLogger.context.trace<void>(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.validation,
        () {
          if (db
                  .select(
                    "SELECT version FROM media_versions WHERE owner='objects'",
                  )
                  .firstOrNull?['version'] !=
              4) {
            throw StateError('Canonical media requires foreground migration');
          }
        },
        checkpoint: DiagnosticCheckpoint.mediaBootstrapSchema,
      );
    }
    if (_temporary == null) await _prepareTemporaryRuntime();
    if (recoverRuntime) {
      // Normal foreground recovery consumes only committed pending work; it
      // never discovers legacy roots or rebuilds attachment/avatar references.
      await _collectGarbage(db);
      await _cleanupPickedMedia(db, limit: 16, maxBytes: 64 * 1024 * 1024);
    }
  });

  @override
  Future<String> importPickedMedia(
    PickedMediaSource source,
    int maxBytes,
  ) => _locked((db) async {
    final file = File(source.path);
    if (maxBytes <= 0 || await file.length() > maxBytes) {
      throw const FormatException('Picked media exceeds source limits');
    }
    if (source.ownership == PickedMediaOwnership.sdkTemporaryCopy) {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.resolveSymbolicLinks() != file.absolute.path) {
        throw StateError('Picker source changed type');
      }
      if (db.select('SELECT 1 FROM media_picker_inventory WHERE source=?', [
            file.path,
          ]).isEmpty &&
          (db
                      .select(
                        "SELECT count(*) n FROM media_picker_inventory WHERE state LIKE 'sdk_%'",
                      )
                      .single['n']
                  as int) >=
              4096) {
        throw StateError('Picker inventory limit reached');
      }
      await _executeWrite(
        db,
        'INSERT INTO media_picker_inventory VALUES (?, ?, ?) '
        'ON CONFLICT(source) DO UPDATE SET size=excluded.size, state=excluded.state',
        [
          file.path,
          await file.length(),
          'sdk_v1:${_temporary!.path.split('/').last}',
        ],
      );
    }
    return _promoteSdkPickerCopy(
      db,
      file,
      source.name,
      cleanup: source.ownership == PickedMediaOwnership.sdkTemporaryCopy,
    );
  });

  Future<String> _promoteSdkPickerCopy(
    Database db,
    File file,
    String name, {
    required bool cleanup,
  }) async {
    // Reuse durable recovery evidence: failed Chat/Profile commit must never
    // make the canonical object collectible or destroy the only surviving copy.
    // Historical recovery evidence has a separate retention policy and must
    // not consume the bounded active picker handoff budget.
    // Legacy picker:* also names migrated archives; preserve those references
    // and identify new SDK handoffs with a distinct versioned attachment prefix.
    final fingerprint = await _fingerprintMedia(file.path);
    final size = fingerprint.size;
    final digest = fingerprint.digest;
    var additional = size;
    for (final row in db.select(
      "SELECT id FROM media_objects WHERE digest=? AND size=? AND id IN "
      "(SELECT media_id FROM media_references WHERE owner='_migration_recovery' "
      "AND attachment GLOB 'sdk-picker-v1:*')",
      [digest, size],
    )) {
      if (await _matchesCanonicalCopy(row['id'] as String, file)) {
        additional = 0;
        break;
      }
    }
    final archived =
        db
                .select(
                  "SELECT coalesce(sum(size),0) AS n FROM media_objects WHERE id IN "
                  "(SELECT media_id FROM media_references WHERE owner='_migration_recovery' "
                  "AND attachment GLOB 'sdk-picker-v1:*')",
                )
                .single['n']
            as int;
    if (size > recoveryEvidenceLimit ||
        archived + additional > recoveryEvidenceLimit) {
      throw StateError('Picker recovery evidence budget exceeded');
    }
    final reference = 'sdk-picker-v1:${sha256.convert(utf8.encode(file.path))}';
    if (db.select(
          "SELECT 1 FROM media_references WHERE owner='_migration_recovery' AND attachment=?",
          [reference],
        ).isEmpty &&
        (db
                    .select(
                      "SELECT count(*) n FROM media_references WHERE owner='_migration_recovery' "
                      "AND attachment GLOB 'sdk-picker-v1:*'",
                    )
                    .single['n']
                as int) >=
            4096) {
      throw StateError('Picker recovery reference limit reached');
    }
    final canonical = await _import(
      db,
      file,
      '_migration_recovery',
      reference,
      name,
      fingerprint: fingerprint,
    );
    final id = _id(canonical)!;
    if (cleanup) {
      await _executeWrite(
        db,
        'INSERT INTO media_legacy_sources VALUES (?, ?, 0) '
        'ON CONFLICT(source) DO UPDATE SET object_id=excluded.object_id, cleaned=0',
        [file.path, id],
      );
      try {
        await _retireSdkPickerCopy(db, file, id);
      } catch (_) {
        // Canonical handoff succeeded. One bounded startup pass can retry the
        // durable journal; no background polling or destructive fallback.
        AppFileLogger.log('[media] picker source cleanup deferred');
      }
    }
    return canonical;
  }

  Future<void> _retireSdkPickerCopy(Database db, File file, String id) async {
    if (_referencesPickerSource(db, file.path) ||
        !await _matchesCanonicalCopy(id, file)) {
      return;
    }
    // Parent symlinks or a replacement file never inherit deletion authority.
    if (await file.resolveSymbolicLinks() != file.absolute.path) return;
    await file.delete();
    await _markSourceCleaned(db, file.path);
    await _executeWrite(
      db,
      'DELETE FROM media_picker_inventory WHERE source=?',
      [file.path],
    );
    AppFileLogger.log('[media] picker redundant copy retired');
  }

  Future<void> _recoverSdkPickerCopies(
    Directory runtime,
    bool Function(int) reserveRecovery,
  ) async {
    final db = _database();
    try {
      final rows = db.select(
        "SELECT i.source, i.size, s.object_id FROM media_picker_inventory i "
        "LEFT JOIN media_legacy_sources s ON s.source=i.source "
        'WHERE i.state=? LIMIT 16',
        ['sdk_v1:${runtime.path.split('/').last}'],
      );
      for (final row in rows) {
        try {
          final file = File(row['source'] as String);
          final type = await FileSystemEntity.type(
            file.path,
            followLinks: false,
          );
          if (type == FileSystemEntityType.notFound) {
            db.execute('DELETE FROM media_picker_inventory WHERE source=?', [
              file.path,
            ]);
            continue;
          }
          if (type != FileSystemEntityType.file ||
              await file.resolveSymbolicLinks() != file.absolute.path) {
            continue;
          }
          final size = await file.length();
          if (size != row['size']) continue;
          if (!reserveRecovery(size)) return;
          final id = row['object_id'] as String?;
          if (id != null) {
            await _retireSdkPickerCopy(db, file, id);
          } else {
            // An interrupted import is not a completed object. Preserve source:
            // another engine may still be using this SDK path. Explicit selection
            // may retry through importPickedMedia; startup never steals ownership.
            AppFileLogger.log('[media] picker sole source recovery pending');
          }
        } catch (_) {
          AppFileLogger.log('[media] picker recovery deferred');
        }
      }
    } finally {
      db.close();
    }
  }

  void _prepareReferenceSchema(Database db) {
    db.execute(
      'CREATE INDEX IF NOT EXISTS media_content_lookup ON media_objects(digest, size)',
    );
    db.execute(
      'CREATE TABLE IF NOT EXISTS media_references (owner TEXT NOT NULL, attachment TEXT NOT NULL, media_id TEXT NOT NULL, filename TEXT NOT NULL, object_kind TEXT NOT NULL, PRIMARY KEY(owner, attachment))',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS media_reference_object ON media_references(media_id)',
    );
    db.execute(
      'CREATE TABLE IF NOT EXISTS message_attachments (peer_id TEXT NOT NULL, message_id TEXT NOT NULL, media_id TEXT, thumbnail_media_id TEXT, filename TEXT, mime_type TEXT, PRIMARY KEY(peer_id, message_id))',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS message_attachment_object ON message_attachments(media_id)',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS message_thumbnail_object ON message_attachments(thumbnail_media_id)',
    );
    db.execute(
      'CREATE TABLE IF NOT EXISTS media_derivations (source_media_id TEXT NOT NULL, media_id TEXT NOT NULL, version INTEGER NOT NULL, PRIMARY KEY(source_media_id, media_id))',
    );
    db.execute(
      'CREATE TABLE IF NOT EXISTS media_gc (media_id TEXT PRIMARY KEY)',
    );
    if (db
            .select("SELECT version FROM media_versions WHERE owner='objects'")
            .firstOrNull?['version'] !=
        4) {
      db.execute(
        "INSERT OR IGNORE INTO media_references SELECT owner, attachment, id, filename, CASE WHEN owner='_avatars' THEN 'user_avatar' WHEN attachment LIKE 'group-avatar:%' THEN 'group_avatar' WHEN attachment LIKE '%:thumbnail' THEN 'image_thumbnail' ELSE 'attachment' END FROM media_objects WHERE attachment != '' AND owner NOT IN ('_avatars', '_group_avatars') AND id NOT IN (SELECT media_id FROM media_gc)",
      );
    }
    for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
      final old = operation == 'INSERT'
          ? ''
          : '''
        DELETE FROM message_attachments WHERE peer_id=OLD.peer_id AND message_id=OLD.message_id;
        DELETE FROM media_references WHERE owner=OLD.peer_id AND (attachment=OLD.message_id OR attachment=OLD.message_id || ':thumbnail');
        INSERT INTO media_gc SELECT id FROM media_objects
          WHERE (id=(CASE WHEN json_extract(OLD.payload_json, '\$.localFilePath') LIKE 'media:v2:%' THEN substr(json_extract(OLD.payload_json, '\$.localFilePath'), -32) ELSE substr(json_extract(OLD.payload_json, '\$.localFilePath'), -36, 32) END)
             OR id=(CASE WHEN json_extract(OLD.payload_json, '\$.thumbnailPath') LIKE 'media:v2:%' THEN substr(json_extract(OLD.payload_json, '\$.thumbnailPath'), -32) ELSE substr(json_extract(OLD.payload_json, '\$.thumbnailPath'), -36, 32) END))
            AND NOT EXISTS (SELECT 1 FROM media_gc g WHERE g.media_id=media_objects.id);
      ''';
      final fresh = operation == 'DELETE'
          ? ''
          : '''
        ${_attachmentInsert('NEW.peer_id', 'NEW.message_id', 'NEW.payload_json')};
        INSERT INTO media_references
          SELECT peer_id, message_id, media_id, COALESCE(filename, ''), 'attachment'
          FROM message_attachments WHERE peer_id=NEW.peer_id AND message_id=NEW.message_id AND media_id IS NOT NULL
          ON CONFLICT(owner, attachment) DO UPDATE SET media_id=excluded.media_id, filename=excluded.filename, object_kind=excluded.object_kind;
        INSERT INTO media_references
          SELECT peer_id, message_id || ':thumbnail', thumbnail_media_id, COALESCE(filename, ''), 'image_thumbnail'
          FROM message_attachments WHERE peer_id=NEW.peer_id AND message_id=NEW.message_id AND thumbnail_media_id IS NOT NULL
          ON CONFLICT(owner, attachment) DO UPDATE SET media_id=excluded.media_id, filename=excluded.filename, object_kind=excluded.object_kind;
        INSERT INTO media_derivations
          SELECT media_id, thumbnail_media_id, 1 FROM message_attachments
          WHERE peer_id=NEW.peer_id AND message_id=NEW.message_id AND media_id IS NOT NULL AND thumbnail_media_id IS NOT NULL
          ON CONFLICT(source_media_id, media_id) DO NOTHING;
      ''';
      // Outer chat UPSERTs can override OR IGNORE/REPLACE in trigger bodies.
      // Refresh installed triggers atomically; explicit UPSERTs stay idempotent.
      final trigger = 'media_attachment_${operation.toLowerCase()}';
      db.execute('DROP TRIGGER IF EXISTS $trigger');
      db.execute(
        'CREATE TRIGGER $trigger AFTER $operation ON chat_messages BEGIN $old $fresh END',
      );
    }
  }

  String _attachmentInsert(String peer, String message, String payload) =>
      '''
    INSERT INTO message_attachments
    SELECT $peer, $message,
      (SELECT id FROM media_objects WHERE id=(CASE WHEN json_extract($payload, '\$.localFilePath') LIKE 'media:v2:%' THEN substr(json_extract($payload, '\$.localFilePath'), -32) ELSE substr(json_extract($payload, '\$.localFilePath'), -36, 32) END)),
      (SELECT id FROM media_objects WHERE id=(CASE WHEN json_extract($payload, '\$.thumbnailPath') LIKE 'media:v2:%' THEN substr(json_extract($payload, '\$.thumbnailPath'), -32) ELSE substr(json_extract($payload, '\$.thumbnailPath'), -36, 32) END)),
      json_extract($payload, '\$.fileName'), json_extract($payload, '\$.mimeType')
    WHERE EXISTS (SELECT 1 FROM media_objects WHERE id=(CASE WHEN json_extract($payload, '\$.localFilePath') LIKE 'media:v2:%' THEN substr(json_extract($payload, '\$.localFilePath'), -32) ELSE substr(json_extract($payload, '\$.localFilePath'), -36, 32) END)
      OR id=(CASE WHEN json_extract($payload, '\$.thumbnailPath') LIKE 'media:v2:%' THEN substr(json_extract($payload, '\$.thumbnailPath'), -32) ELSE substr(json_extract($payload, '\$.thumbnailPath'), -36, 32) END))
    ON CONFLICT(peer_id, message_id) DO UPDATE SET media_id=excluded.media_id, thumbnail_media_id=excluded.thumbnail_media_id, filename=excluded.filename, mime_type=excluded.mime_type
  ''';

  // Owner metadata lives only in SQLCipher, never in the disk taxonomy.
  String _avatarSourceKey(String row) =>
      "$row.box || ':' || CASE WHEN json_array_length($row.path)=1 "
      "THEN 'local' ELSE json_remove($row.path, '\$[#-1]') END";

  void _prepareAvatarSchema(Database db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS avatar_references ('
      'source_key TEXT PRIMARY KEY, owner_kind TEXT NOT NULL, owner_id TEXT NOT NULL, '
      'media_id TEXT NOT NULL, version INTEGER NOT NULL, object_kind TEXT NOT NULL)',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS avatar_reference_object ON avatar_references(media_id)',
    );
    db.execute(r'''
      CREATE VIEW IF NOT EXISTS avatar_reference_sources AS
      SELECT s.box || ':' || CASE WHEN json_array_length(s.path)=1
        THEN 'local' ELSE json_remove(s.path, '$[#-1]') END AS source_key,
        CASE WHEN json_array_length(s.path)=1 THEN 'local_profile'
          WHEN json_extract(s.path, '$[0]')='peer_avatars_v1' THEN 'peer'
          ELSE 'group' END AS owner_kind,
        CASE WHEN json_array_length(s.path)=1 THEN 'local'
          ELSE json_extract(s.path, '$[1]') END AS owner_id,
        m.id AS media_id,
        COALESCE((SELECT CAST(json_extract(v.value_json, '$') AS INTEGER)
          FROM application_state_nodes v WHERE v.box=s.box AND v.path=
          CASE WHEN json_array_length(s.path)=1 THEN '["local_avatar_revision_v1"]'
            ELSE json_set(s.path, '$[#-1]', CASE WHEN json_extract(s.path, '$[0]')='peer_avatars_v1'
              THEN 'revision' ELSE 'avatarRevision' END) END), 1) AS version,
        CASE WHEN s.box='peerlink.group_meta' OR json_extract(s.path, '$[0]')='peerlink.group_meta.v1'
          THEN 'group_avatar' ELSE 'user_avatar' END AS object_kind
      FROM application_state_nodes s JOIN media_objects m
        ON json_extract(s.value_json, '$')='media:v2:' || m.id
      WHERE s.kind='value' AND (
        (s.box='peerlink.settings' AND s.path='["local_avatar_path_v1"]') OR
        (s.box='peerlink.settings' AND json_array_length(s.path)=3
          AND json_extract(s.path, '$[0]')='peer_avatars_v1' AND json_extract(s.path, '$[2]')='path') OR
        (s.box='peerlink.group_meta' AND json_array_length(s.path)=3
          AND json_extract(s.path, '$[0]')='state.v1' AND json_extract(s.path, '$[2]')='avatarPath') OR
        (s.box='peerlink.settings' AND json_array_length(s.path)=3
          AND json_extract(s.path, '$[0]')='peerlink.group_meta.v1' AND json_extract(s.path, '$[2]')='avatarPath'))
    ''');
    for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
      final old = operation == 'INSERT'
          ? ''
          : '''
        INSERT INTO media_gc SELECT media_id FROM avatar_references r WHERE source_key=${_avatarSourceKey('OLD')}
          AND NOT EXISTS (SELECT 1 FROM media_gc g WHERE g.media_id=r.media_id);
        DELETE FROM avatar_references WHERE source_key=${_avatarSourceKey('OLD')};
      ''';
      final fresh =
          '''
        DELETE FROM avatar_references WHERE source_key=${_avatarSourceKey(operation == 'DELETE' ? 'OLD' : 'NEW')};
        INSERT INTO avatar_references SELECT * FROM avatar_reference_sources WHERE source_key=${_avatarSourceKey(operation == 'DELETE' ? 'OLD' : 'NEW')};
      ''';
      final row = operation == 'DELETE' ? 'OLD' : 'NEW';
      db.execute(
        'CREATE TRIGGER IF NOT EXISTS avatar_metadata_${operation.toLowerCase()} '
        'AFTER $operation ON application_state_nodes '
        "WHEN ($row.box='peerlink.settings' AND ("
        "$row.path IN ('[\"local_avatar_path_v1\"]', '[\"local_avatar_updated_at_ms_v1\"]', '[\"local_avatar_revision_v1\"]') OR "
        "(json_array_length($row.path)=3 AND json_extract($row.path, '\$[0]') IN ('peer_avatars_v1', 'peerlink.group_meta.v1') "
        "AND json_extract($row.path, '\$[2]') IN ('path', 'updatedAtMs', 'revision', 'avatarPath', 'avatarUpdatedAtMs', 'avatarRevision')))) OR "
        "($row.box='peerlink.group_meta' AND json_array_length($row.path)=3 AND json_extract($row.path, '\$[0]')='state.v1' "
        "AND json_extract($row.path, '\$[2]') IN ('avatarPath', 'avatarUpdatedAtMs', 'avatarRevision')) "
        'BEGIN $old $fresh END',
      );
    }
  }

  Future<void> _rebuildAvatars(Database db) async {
    await _beginWrite(db);
    try {
      db.execute(
        'INSERT OR IGNORE INTO media_gc SELECT media_id FROM avatar_references',
      );
      db.execute('DELETE FROM avatar_references');
      db.execute(
        'INSERT INTO avatar_references SELECT * FROM avatar_reference_sources',
      );
      // Published metadata replaces provisional aliases. Do not sweep unrelated
      // stages: another live engine may still be committing its avatar metadata.
      db.execute(
        "INSERT OR IGNORE INTO media_gc SELECT media_id FROM media_references WHERE object_kind IN ('user_avatar', 'group_avatar') AND media_id IN (SELECT media_id FROM avatar_references)",
      );
      db.execute(
        "DELETE FROM media_references WHERE object_kind IN ('user_avatar', 'group_avatar') AND media_id IN (SELECT media_id FROM avatar_references)",
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> _rebuildAttachments(Database db) async {
    await _beginWrite(db);
    try {
      db.execute('DELETE FROM message_attachments');
      db.execute(
        _attachmentInsert(
          'm.peer_id',
          'm.message_id',
          'm.payload_json',
        ).replaceFirst(
          '    WHERE EXISTS',
          '    FROM chat_messages m WHERE EXISTS',
        ),
      );
      db.execute(
        'INSERT OR IGNORE INTO media_derivations SELECT media_id, thumbnail_media_id, 1 FROM message_attachments WHERE media_id IS NOT NULL AND thumbnail_media_id IS NOT NULL',
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> _deduplicateHistoricalObjects(Database db) async {
    // Each duplicate is authenticated and byte-compared before references move.
    // COMMIT precedes queued removal, so restart never exposes deleted authority.
    final duplicates = db.select(
      'SELECT digest, size FROM media_objects GROUP BY digest, size HAVING COUNT(*) > 1',
    );
    for (final group in duplicates) {
      final rows = db.select(
        'SELECT id FROM media_objects WHERE digest=? AND size=? ORDER BY id',
        [group['digest'], group['size']],
      );
      final keep = rows.first['id'] as String;
      final readable = File(
        '${_temporary!.path}/${EncryptedMediaFormat.randomId()}.stage',
      );
      try {
        final digest = await _decryptWorker(
          _object(keep).path,
          readable.path,
          keep,
          List<int>.from(_key!),
          nativeCrypto,
        );
        if (digest != group['digest']) {
          throw StateError('Media migration integrity conflict');
        }
        for (final row in rows.skip(1)) {
          final discard = row['id'] as String;
          if (!await _matchesSource(readable, discard, digest)) {
            throw StateError('Media migration content conflict');
          }
          await _beginWrite(db);
          try {
            for (final table in [
              ('chat_messages', 'payload_json'),
              ('chat_summaries', 'last_message_json'),
              ('application_state_nodes', 'value_json'),
            ]) {
              for (final old in [
                paths.encode(_object(discard).path)!,
                _object(discard).path,
              ]) {
                final replacement = old.startsWith(MediaPathCodec.objectPrefix)
                    ? paths.encode(_object(keep).path)!
                    : _object(keep).path;
                db.execute(
                  'UPDATE ${table.$1} SET ${table.$2}=replace(${table.$2}, ?, ?) WHERE instr(${table.$2}, ?) > 0',
                  [old, replacement, old],
                );
              }
            }
            db.execute(
              'UPDATE media_references SET media_id=? WHERE media_id=?',
              [keep, discard],
            );
            db.execute(
              'UPDATE media_legacy_sources SET object_id=? WHERE object_id=?',
              [keep, discard],
            );
            db.execute('INSERT OR IGNORE INTO media_gc VALUES (?)', [discard]);
            db.execute('COMMIT');
          } catch (_) {
            db.execute('ROLLBACK');
            rethrow;
          }
        }
      } finally {
        if (await readable.exists()) await readable.delete();
      }
    }
  }

  Future<T> _preparationStep<T>(
    DiagnosticCheckpoint checkpoint,
    Future<T> Function() operation,
  ) {
    if (!capturePreparationFailures) return operation();
    return AppFileLogger.context.trace<T>(
      DiagnosticEventCode.storageAdmission,
      DiagnosticComponent.storage,
      DiagnosticStage.admission,
      operation,
      checkpoint: checkpoint,
      captureFailure: true,
    );
  }

  Future<void> _prepareTemporaryRuntime() => AppFileLogger.context.trace<void>(
    DiagnosticEventCode.storageAdmission,
    DiagnosticComponent.storage,
    DiagnosticStage.admission,
    _prepareTemporaryRuntimeImpl,
    checkpoint: DiagnosticCheckpoint.mediaTemporaryRuntime,
    captureFailure: capturePreparationFailures,
  );

  Future<void> _prepareTemporaryRuntimeImpl() async {
    // A runtime owns only its random temporary directory. Other engines can
    // overlap; never erase their recent temporary files on startup.
    final base = await AppFileLogger.context.trace(
      DiagnosticEventCode.storageAdmission,
      DiagnosticComponent.storage,
      DiagnosticStage.admission,
      () async {
        final prepare = prepareTemporaryBase;
        final base = prepare == null
            ? Directory('${Directory.systemTemp.path}/peerlink-media-v1')
            : await prepare();
        if (prepare == null) {
          await StorageFilesystemProtection.prepareTemporary(base);
        }
        return base;
      },
      checkpoint: DiagnosticCheckpoint.mediaTemporaryProtection,
      captureFailure: capturePreparationFailures,
    );
    await base.create(recursive: true);
    var recoveryFiles = 0;
    var recoveryBytes = 0;
    bool reserveRecovery(int size) {
      if (recoveryFiles >= 16 || recoveryBytes + size > 64 * 1024 * 1024) {
        return false;
      }
      recoveryFiles++;
      recoveryBytes += size;
      return true;
    }

    var runtimes = 0;
    await for (final entry in base.list(followLinks: false)) {
      if (++runtimes > 128) break;
      if (entry is! Directory) continue;
      try {
        await _recoverTemporaryRuntime(entry, reserveRecovery);
      } catch (_) {
        AppFileLogger.log('[media] stale runtime recovery deferred');
      }
    }
    _temporary = await base.createTemp('runtime-');
    final lease = File('${_temporary!.path}/.lease');
    await lease.writeAsString(
      jsonEncode({'version': Platform.isIOS ? 2 : 1, 'pid': pid}),
      flush: true,
    );
    if (!Platform.isIOS) {
      _runtimeLock = await lease.open(mode: FileMode.append);
      await _runtimeLock!.lock(FileLock.exclusive);
    }
    _heartbeat = Timer.periodic(const Duration(minutes: 5), (_) {
      lease.setLastModified(DateTime.now()).catchError((Object _) {
        AppFileLogger.log('[media] temporary runtime heartbeat failed');
      });
    });
  }

  Future<void> _recoverTemporaryRuntime(
    Directory directory,
    bool Function(int size) reserveRecovery,
  ) async {
    final lease = File('${directory.path}/.lease');
    if (await FileSystemEntity.type(lease.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    final stat = await lease.stat();
    if (stat.size > 128 ||
        DateTime.now().difference(stat.modified) <= temporaryLifetime) {
      return;
    }
    // Old markers lack an ownership/lock contract. POSIX locks can be process
    // scoped; skip same-process engines as well as actively locked runtimes.
    final marker = jsonDecode(await lease.readAsString());
    if (marker is! Map || marker['pid'] is! int || marker['pid'] == pid) {
      return;
    }
    if (marker['version'] == 2 && (Platform.isIOS || Platform.isMacOS)) {
      // Signal zero only checks existence. PID reuse and permission denial
      // conservatively preserve the other runtime's files.
      final owner = marker['pid'] as int;
      if (owner <= 0 || owner > 0x7fffffff) return;
      final libc = ffi.DynamicLibrary.process();
      final errnoPointer = libc
          .lookupFunction<
            ffi.Pointer<ffi.Int32> Function(),
            ffi.Pointer<ffi.Int32> Function()
          >('__error', isLeaf: true);
      final probe = libc
          .lookupFunction<
            ffi.Int32 Function(ffi.Int32, ffi.Int32),
            int Function(int, int)
          >('kill', isLeaf: true);
      final error = errnoPointer();
      if (probe(owner, 0) == 0 || error.value != 3 /* Darwin ESRCH */ ) return;
    } else if (marker['version'] != 1) {
      return;
    }
    final handle = await lease.open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.exclusive);
      if (DateTime.now().difference((await lease.stat()).modified) <=
          temporaryLifetime) {
        return;
      }
      var count = 0;
      await _recoverSdkPickerCopies(directory, reserveRecovery);
      await for (final entry in directory.list(followLinks: false)) {
        if (++count > 1024) break;
        if (entry is! File || entry.path == lease.path) continue;
        // The name only selects a candidate. Authenticated ciphertext and an
        // exact plaintext hash/size match authorize deleting this copy.
        final name = entry.uri.pathSegments.last;
        // Versioned runtime lease proves ownership of these disposable network
        // ciphertext stages. They are never captures or resumable checkpoints.
        if (RegExp(
          r'^[a-f0-9]{32}\.relay(?:\.replica[0-2])?$',
        ).hasMatch(name)) {
          if (!reserveRecovery(await entry.length())) return;
          await entry.delete();
          continue;
        }
        final match = RegExp(r'^([a-f0-9]{32})\.[a-z0-9]+$').firstMatch(name);
        if (match == null) continue;
        final id = match[1]!;
        if (name != '$id${_presentationExtension(id)}') continue;
        if (!reserveRecovery(await entry.length())) return;
        if (await _matchesCanonicalCopy(id, entry)) await entry.delete();
      }
      // Preserve writable captures, stages, unknowns and all legacy runtimes.
      // Never recursively delete a previous runtime or arbitrary system tmp.
    } finally {
      await handle.close();
    }
    await _removeEmptyRuntime(directory);
  }

  Future<void> _removeEmptyRuntime(Directory runtime) async {
    final db = _database();
    try {
      if (db.select(
        'SELECT 1 FROM media_picker_inventory WHERE state=? LIMIT 1',
        ['sdk_v1:${runtime.path.split('/').last}'],
      ).isNotEmpty) {
        return;
      }
      final entries = await runtime.list(followLinks: false).take(2).toList();
      final marker = File('${runtime.path}/.lease');
      if (entries.length == 1 && entries.single.path == marker.path) {
        await marker.delete();
        await runtime
            .delete(); // Nonrecursive; a concurrent/unknown child survives.
      }
    } catch (_) {
      AppFileLogger.log('[media] empty runtime retirement deferred');
    } finally {
      db.close();
    }
  }

  Future<bool> _matchesCanonicalCopy(String id, File plaintext) async {
    final db = _database();
    late final Row? row;
    try {
      row = db.select('SELECT digest, size FROM media_objects WHERE id=?', [
        id,
      ]).firstOrNull;
    } finally {
      db.close();
    }
    if (row == null ||
        await FileSystemEntity.type(plaintext.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await plaintext.length() != row['size']) {
      return false;
    }
    final digest = await _decryptWorker(
      _object(id).path,
      null,
      id,
      List<int>.from(_key!),
      nativeCrypto,
    );
    return digest == row['digest'] &&
        (await _fingerprintMedia(plaintext.path)).digest == digest;
  }

  @override
  Future<LocalMediaLease> createWritableMedia({required String extension}) {
    if (_closed || _temporary == null) {
      throw StateError('Media storage not ready');
    }
    return _track(_createWritableMedia(extension));
  }

  Future<LocalMediaLease> _createWritableMedia(String extension) async {
    if (extension != '.m4a' &&
        extension != '.mp4' &&
        extension != '.mov' &&
        extension != '.m4v') {
      throw ArgumentError.value(
        extension,
        'extension',
        'Unsupported media type',
      );
    }
    final filename = EncryptedMediaFormat.randomId();
    final file = File('${_temporary!.path}/$filename$extension');
    await file.create(exclusive: true);
    return LocalMediaLease(file.path, () async {
      // Never touch arbitrary external picker or gallery paths.
      if (await file.exists()) await file.delete();
    });
  }

  File _object(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid media ID');
    }
    return File('${root.path}/media/objects/${id.substring(0, 2)}/$id.plm');
  }

  String? _id(String? path) {
    final resolved = paths.resolve(path);
    if (resolved == null ||
        !resolved.startsWith('${root.path}/media/objects/')) {
      return null;
    }
    final id = resolved.split('/').last.replaceFirst(RegExp(r'\.plm$'), '');
    return _object(id).path == resolved ? id : null;
  }

  String? resolveLegacyPath(String path) {
    final marker = path.lastIndexOf('/media/');
    final relative = path.startsWith(MediaPathCodec.prefix)
        ? path.substring(MediaPathCodec.prefix.length)
        : marker < 0
        ? null
        : path.substring(marker + 7);
    if (relative == null || !relative.contains('/')) return null;
    final db = _database();
    try {
      final migrated = db.select(
        'SELECT object_id FROM media_legacy_sources WHERE source=? OR substr(source, -?)=?',
        [path, '/media/$relative'.length, '/media/$relative'],
      ).firstOrNull;
      String? id = migrated?['object_id'] as String?;
      if (id == null) {
        final parts = relative.split('/');
        final rows = db.select(
          "SELECT media_id AS id FROM media_references WHERE owner=? AND attachment || '-' || filename=?",
          [parts.first, parts.last],
        );
        if (rows.length == 1) id = rows.single['id'] as String;
      }
      if (id == null) return null;
      final file = _object(id);
      return file.existsSync() ? file.path : null;
    } finally {
      db.close();
    }
  }

  Future<String> saveBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required List<int> bytes,
  }) {
    if (_closed || _temporary == null) {
      throw StateError('Media storage not ready');
    }
    return _track(
      _saveBytes(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        bytes: bytes,
      ),
    );
  }

  /// Ciphertext-only disposable stage. There is no range/checkpoint authority.
  @override
  Future<LocalMediaLease> createEncryptedDownload() async {
    if (_closed || _temporary == null) {
      throw StateError('Media storage not ready');
    }
    final file = File(
      '${_temporary!.path}/${EncryptedMediaFormat.randomId()}.relay',
    );
    await file.create(exclusive: true);
    return LocalMediaLease(file.path, () async {
      if (await file.exists()) await file.delete();
    });
  }

  @override
  Future<Uint8List> readEncryptedDownload(String path, int maxBytes) async {
    final file = File(path);
    if (_closed ||
        file.parent.path != _temporary?.path ||
        !RegExp(
          r'^[a-f0-9]{32}\.relay$',
        ).hasMatch(file.uri.pathSegments.last) ||
        maxBytes <= 0 ||
        maxBytes > 8 * 1024 * 1024 ||
        await file.length() > maxBytes) {
      throw const FormatException('Invalid encrypted media stage');
    }
    return file.readAsBytes();
  }

  /// Bounded authenticated plaintext crosses directly into PLM1; no plaintext
  /// temporary source or validation copy is created by this import path.
  @override
  Future<String> saveAuthenticatedBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List bytes,
  }) => _saveAuthenticatedBytes(
    peerId: peerId,
    messageId: messageId,
    fileName: fileName,
    bytes: bytes,
    maxBytes: 8 * 1024 * 1024,
  );

  Future<String> _saveAuthenticatedBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List bytes,
    required int maxBytes,
  }) => _locked((db) async {
    if (bytes.isEmpty || bytes.length > maxBytes) {
      throw const FormatException('Bounded authenticated media exceeds limits');
    }
    final digest = sha256.convert(bytes).toString();
    for (final row in db.select(
      'SELECT id FROM media_objects WHERE digest=? AND size=?',
      [digest, bytes.length],
    )) {
      final id = row['id'] as String;
      final actual = await EncryptedMediaFormat.decrypt(
        source: _object(id).path,
        objectId: id,
        key: _key!,
        nativeCrypto: nativeCrypto,
        expectedSize: bytes.length,
      );
      if (actual != digest) {
        throw const FormatException('Media integrity conflict');
      }
      await _beginWrite(db);
      try {
        _attach(db, id, peerId, messageId, fileName);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      return _object(id).path;
    }
    final id = EncryptedMediaFormat.randomId();
    final target = _object(id);
    final stage = File('${target.path}.stage');
    await target.parent.create(recursive: true);
    // Reuse existing GC journal before creating bytes. Kill before/after rename
    // leaves a bounded recoverable encrypted candidate, never a visible object.
    await _beginWrite(db);
    try {
      db.execute('INSERT OR IGNORE INTO media_gc VALUES (?)', [id]);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    try {
      final written = await EncryptedMediaFormat.encrypt(
        sourceBytes: bytes,
        destination: stage.path,
        objectId: id,
        key: _key!,
        nativeCrypto: nativeCrypto,
      );
      final verified = await EncryptedMediaFormat.decrypt(
        source: stage.path,
        objectId: id,
        key: _key!,
        nativeCrypto: nativeCrypto,
        expectedSize: bytes.length,
      );
      if (written != digest || verified != digest) {
        throw const FormatException('Media integrity mismatch');
      }
      await stage.rename(target.path);
      await _beginWrite(db);
      try {
        db.execute('INSERT INTO media_objects VALUES (?, ?, ?, ?, ?, ?, 1)', [
          id,
          peerId,
          messageId,
          fileName,
          bytes.length,
          digest,
        ]);
        _attach(db, id, peerId, messageId, fileName);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      return target.path;
    } finally {
      if (await stage.exists()) await stage.delete();
      // An interrupted, unindexed encrypted object is never a ready reference.
    }
  });

  /// Existing media reference/index is the durable *complete* checkpoint.
  /// No partial transport offset is authoritative. Revalidate on every recovery.
  @override
  Future<String?> recoverAuthenticatedMedia(
    String peerId,
    String messageId,
    int expectedSize,
  ) => _locked((db) async {
    final row = db.select(
      'SELECT o.id, o.size, o.digest FROM media_references r '
      'JOIN media_objects o ON o.id=r.media_id WHERE r.owner=? AND r.attachment=?',
      [peerId, messageId],
    ).firstOrNull;
    if (row == null) return null;
    final id = row['id'] as String;
    if (row['size'] != expectedSize) {
      throw const FormatException('Media checkpoint size mismatch');
    }
    final digest = await EncryptedMediaFormat.decrypt(
      source: _object(id).path,
      objectId: id,
      key: _key!,
      expectedSize: expectedSize,
      nativeCrypto: nativeCrypto,
    );
    if (digest != row['digest']) {
      throw const FormatException('Media checkpoint digest mismatch');
    }
    return _object(id).path;
  });

  Future<String> _saveBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required List<int> bytes,
  }) async {
    // Incoming relay payloads may exceed 8 MiB. Reuse the encrypted
    // file-import owner instead of rejecting a fully downloaded attachment.
    // The source payload is already in memory at this API boundary; staging
    // it in bounded chunks avoids a second full-sized write buffer.
    final stage = File(
      '${_temporary!.path}/${EncryptedMediaFormat.randomId()}.stage',
    );
    try {
      // Await bounded writes in a worker. Filling an IOSink in a synchronous
      // loop used to allocate/buffer the entire received video on the UI thread.
      final timing = Stopwatch()..start();
      await _writeMediaStage(stage.path, bytes);
      AppFileLogger.log(
        '[media] timing stage=received_stage elapsed_ms=${timing.elapsedMilliseconds}',
        diagnostic: true,
      );
      return await saveFile(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        sourcePath: stage.path,
      );
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }

  Future<String> saveFile({
    required String peerId,
    required String messageId,
    required String fileName,
    required String sourcePath,
  }) {
    if (_closed) throw StateError('Media store closed');
    return _track(
      _saveFile(
        peerId: peerId,
        messageId: messageId,
        fileName: fileName,
        sourcePath: sourcePath,
      ),
    );
  }

  /// One authenticated read into bounded RAM for existing whole-blob transport.
  /// The mutation lease excludes GC until verification finishes. No plaintext
  /// presentation file, presentation cache or release-time rehash is needed.
  Future<Uint8List> readMediaBytes(String path, int maxBytes) => _locked((
    db,
  ) async {
    if (maxBytes < 0 || maxBytes > recoveryEvidenceLimit) {
      throw ArgumentError('Invalid media memory limit');
    }
    final id = _id(path);
    if (id == null) throw StateError('Canonical media source required');
    final row = db.select('SELECT size,digest FROM media_objects WHERE id=?', [
      id,
    ]).singleOrNull;
    if (row == null || (row['size'] as int) > maxBytes) {
      throw StateError('Media memory read unavailable');
    }
    final trusted = await root.resolveSymbolicLinks();
    final source = File('$trusted/media/objects/${id.substring(0, 2)}/$id.plm');
    if (await source.resolveSymbolicLinks() != source.absolute.path) {
      throw StateError('Unsafe canonical media source');
    }
    return _readMediaBytesWorker(
      source.path,
      id,
      List<int>.from(_key!),
      nativeCrypto,
      maxBytes,
      row['size'] as int,
      row['digest'] as String,
    );
  });

  Future<String> _saveFile({
    required String peerId,
    required String messageId,
    required String fileName,
    required String sourcePath,
  }) async {
    final canonicalId = _id(sourcePath);
    if (canonicalId != null) {
      // Reuse the immutable picker/send/retry PLM1 object after authentication.
      // Do not create a full plaintext presentation and import the video again.
      return _locked((db) async {
        final row = db.select(
          'SELECT size,digest FROM media_objects WHERE id=?',
          [canonicalId],
        ).singleOrNull;
        if (row == null) throw StateError('Media source missing');
        final object = _object(canonicalId);
        final existing = db.select(
          'SELECT 1 FROM media_references '
          'WHERE owner=? AND attachment=? AND media_id=? AND filename=?',
          [peerId, messageId, canonicalId, fileName],
        ).isNotEmpty;
        if (existing && await object.exists()) {
          // Idempotent lookup of the already committed attachment. No bytes
          // are consumed here; the upload reader still authenticates ALL bytes.
          return object.path;
        }
        final digest = await _decryptWorker(
          object.path,
          null,
          canonicalId,
          _key!,
          nativeCrypto,
          expectedSize: row['size'] as int,
        );
        if (digest != row['digest']) {
          throw StateError('Media content integrity conflict');
        }
        await _beginWrite(db);
        try {
          _attach(db, canonicalId, peerId, messageId, fileName);
          db.execute('COMMIT');
        } catch (_) {
          db.execute('ROLLBACK');
          rethrow;
        }
        return object.path;
      });
    }
    final lease = await acquireMedia(sourcePath);
    if (lease == null) throw StateError('Media source missing');
    final readable = lease.path;
    late String result;
    try {
      result = await _locked(
        (db) => _import(db, File(readable), peerId, messageId, fileName),
        finishing: true,
      );
    } finally {
      await lease.release();
    }
    // Keep picker plaintext until the message/outbound commit publishes the
    // canonical locator. The encrypted journal survives a failed chat commit.
    if (await _ownedPickerSource(readable)) {
      await _locked((db) async {
        await _executeWrite(
          db,
          'INSERT INTO media_legacy_sources(source, object_id, cleaned) VALUES (?, ?, 0) '
          'ON CONFLICT(source) DO UPDATE SET object_id=excluded.object_id, cleaned=0',
          [readable, _id(result)!],
        );
      }, finishing: true);
    }
    return result;
  }

  Future<String> _import(
    Database db,
    File source,
    String owner,
    String attachment,
    String filename, {
    ({int size, String digest})? fingerprint,
  }) async {
    fingerprint ??= await _fingerprintMedia(source.path);
    for (final row in db.select(
      'SELECT id FROM media_objects WHERE digest=? AND size=?',
      [fingerprint.digest, fingerprint.size],
    )) {
      final id = row['id'] as String;
      if (!await _object(id).exists()) continue;
      if (!await _matchesSource(source, id, fingerprint.digest)) {
        throw StateError('Media content integrity conflict');
      }
      await _beginWrite(db);
      try {
        _attach(db, id, owner, attachment, filename);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      return _object(id).path;
    }
    final prepared = await _prepareObject(db, source);
    if (prepared.digest != fingerprint.digest ||
        prepared.size != fingerprint.size) {
      await File(prepared.path).delete();
      throw StateError('Media source changed during import');
    }
    onMigrationCheckpoint?.call('before_media_commit');
    await _beginWrite(db);
    try {
      db.execute('INSERT INTO media_objects VALUES (?, ?, ?, ?, ?, ?, 1)', [
        prepared.id,
        owner,
        attachment,
        filename,
        prepared.size,
        prepared.digest,
      ]);
      _attach(db, prepared.id, owner, attachment, filename);
      db.execute('DELETE FROM media_gc WHERE media_id=?', [prepared.id]);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      // Uncommitted bytes are never published or used as authority.
      await File(prepared.path).delete();
      rethrow;
    }
    onMigrationCheckpoint?.call('after_media_commit');
    return prepared.path;
  }

  void _attach(
    Database db,
    String id,
    String owner,
    String attachment,
    String filename,
  ) {
    if (attachment.isEmpty) return;
    final previous =
        db.select(
              'SELECT media_id FROM media_references WHERE owner=? AND attachment=?',
              [owner, attachment],
            ).firstOrNull?['media_id']
            as String?;
    final kind = owner == '_migration_recovery'
        ? 'recovery_evidence'
        : owner == '_avatars'
        ? 'user_avatar'
        : (owner == '_group_avatars' || attachment.startsWith('group-avatar:'))
        ? 'group_avatar'
        : attachment.endsWith(':thumbnail')
        ? 'image_thumbnail'
        : 'attachment';
    db.execute(
      'INSERT OR REPLACE INTO media_references VALUES (?, ?, ?, ?, ?)',
      [owner, attachment, id, filename, kind],
    );
    db.execute('DELETE FROM media_gc WHERE media_id=?', [id]);
    if (previous != null && previous != id) _queueGarbage(db, previous);
  }

  Future<bool> _matchesSource(File source, String id, String digest) async {
    final actual = await _decryptWorker(
      _object(id).path,
      null,
      id,
      List<int>.from(_key!),
      nativeCrypto,
      expectedSize: await source.length(),
    );
    if (actual != digest) throw StateError('Media index validation failed');
    return (await _fingerprintMedia(source.path)).digest == actual;
  }

  Future<_PreparedMedia> _prepareObject(Database db, File source) async {
    final id = EncryptedMediaFormat.randomId();
    // Reuse the bounded media GC journal: process death before index commit
    // must not leak an undiscoverable encrypted object or consume retry space.
    await _executeWrite(db, 'INSERT OR IGNORE INTO media_gc VALUES (?)', [id]);
    final target = _object(id);
    final stage = File('${target.path}.stage');
    await target.parent.create(recursive: true);
    final key = List<int>.from(_key!);
    try {
      onMigrationCheckpoint?.call('before_media_write');
      final size = await source.length();
      final digest = await _encryptValidatedWorker(
        source.path,
        stage.path,
        id,
        key,
        nativeCrypto,
      );
      await stage.rename(target.path);
      onMigrationCheckpoint?.call('after_media_write');
      return _PreparedMedia(id, target.path, size, digest);
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }

  @override
  Future<LocalMediaLease?> acquireSharedMedia(String? path) async {
    final lease = await acquireMedia(path);
    if (lease == null) return null;
    return LocalMediaLease(lease.path, () async {
      final id = _readableId(lease.path);
      if (!_closed && id != null) {
        _unleased.add(id);
        _scheduleExpiry(id);
      }
      await lease.release();
    });
  }

  @override
  Future<String?> openMedia(String? path) async {
    final id = _id(path);
    if (id != null) _unleased.add(id);
    return _openMedia(path);
  }

  Future<String?> _openMedia(String? path) async {
    if (_closed) throw StateError('Media store closed');
    if (path == null || path.isEmpty) return null;
    final id = _id(path);
    if (id == null &&
        (_temporary == null || !path.startsWith('${_temporary!.path}/')) &&
        (path.startsWith('${root.path}/media/') ||
            historicalRoots.any(
              (directory) => path.startsWith('${directory.path}/'),
            ))) {
      return null;
    }
    if (id == null) return await File(path).exists() ? path : null;
    await _retiring[id];
    var active = _opening[id];
    if (active != null) return active;
    if (_waitingOpens >= 128) {
      throw StateError('Media open queue limit reached');
    }
    _waitingOpens++;
    try {
      while (_opening.length >= 4) {
        await Future.any(
          _opening.values.map(
            (future) => future.catchError((Object _) => null),
          ),
        );
      }
    } finally {
      _waitingOpens--;
    }
    if (_closed) throw StateError('Media store closed');
    active = _opening[id];
    if (active != null) return active;
    final future = _open(id);
    _opening[id] = future;
    try {
      return await future;
    } finally {
      _opening.remove(id);
    }
  }

  // Only a trusted extension selected from authenticated canonical metadata is
  // exposed to file-based platform decoders. Never interpolate remote filenames.
  String _presentationExtension(String id) {
    final db = _database();
    try {
      final row = db.select(
        'SELECT filename FROM media_objects WHERE id=? LIMIT 1',
        [id],
      ).firstOrNull;
      final name = (row?['filename'] as String? ?? '').toLowerCase();
      if (name.endsWith('.m4a')) return '.m4a';
      if (name.endsWith('.aac')) return '.aac';
      if (name.endsWith('.mp3')) return '.mp3';
      if (name.endsWith('.wav')) return '.wav';
      for (final extension in const [
        '.jpg',
        '.jpeg',
        '.png',
        '.gif',
        '.webp',
        '.heic',
        '.heif',
        '.bmp',
      ]) {
        if (name.endsWith(extension)) return extension;
      }
      if (name.endsWith('.mov')) return '.mov';
      if (name.endsWith('.m4v')) return '.m4v';
      if (name.endsWith('.mp4')) return '.mp4';
      return '.bin';
    } finally {
      db.close();
    }
  }

  File _presentationFile(String id) =>
      File('${_temporary!.path}/$id${_presentationExtension(id)}');

  String? _readableId(String? path) {
    final canonical = _id(path);
    if (canonical != null || path == null || _temporary == null) {
      return canonical;
    }
    if (File(path).parent.path != _temporary!.path) return null;
    final match = RegExp(
      r'^([a-f0-9]{32})\.[a-z0-9]+$',
    ).firstMatch(File(path).uri.pathSegments.last);
    if (match == null) return null;
    final id = match[1]!;
    return _presentationFile(id).path == path ? id : null;
  }

  Future<String?> _open(String id) async {
    final object = _object(id);
    if (!await object.exists()) return null;
    final temporary = _temporary;
    if (temporary == null) throw StateError('Media storage not ready');
    final file = _presentationFile(id);
    if (await file.exists()) return file.path;
    // Bound both cache cardinality and plaintext bytes. Never evict a file
    // behind a currently open player; callers receive an explicit limit error.
    while (_expiry.length >= 128) {
      final candidate = _expiry.keys
          .where((key) => (_pins[key] ?? 0) == 0)
          .firstOrNull;
      if (candidate == null) throw StateError('Temporary media limit reached');
      await _retire(candidate, expireUnleased: true);
    }
    var total = await object.length();
    await for (final entry in temporary.list()) {
      if (entry is File) total += await entry.length();
    }
    if (total > 4 * 1024 * 1024 * 1024) {
      throw StateError('Temporary media byte limit reached');
    }
    final stage = File('${file.path}.stage');
    final source = object.path;
    final destination = stage.path;
    final key = List<int>.from(_key!);
    try {
      final digest = await _decryptWorker(
        source,
        destination,
        id,
        key,
        nativeCrypto,
      );
      final db = _database();
      try {
        final row = db.select('SELECT digest FROM media_objects WHERE id=?', [
          id,
        ]).firstOrNull;
        if (row == null || row['digest'] != digest) {
          throw StateError('Media index validation failed');
        }
      } finally {
        db.close();
      }
      await stage.rename(file.path);
      _scheduleExpiry(id);
      return file.path;
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }

  @override
  Future<LocalMediaLease?> acquireMedia(String? path) async {
    final id = _readableId(path);
    if (id != null) _pins[id] = (_pins[id] ?? 0) + 1;
    try {
      final readable = await _openMedia(id == null ? path : _object(id).path);
      if (readable == null) {
        if (id != null) _unpin(id);
        return null;
      }
      var unpinned = false;
      return LocalMediaLease(readable, () async {
        if (id == null) return;
        if (!unpinned) {
          _unpin(id);
          unpinned = true;
        }
        if (_closed || (_pins[id] ?? 0) > 0 || _unleased.contains(id)) return;
        await _retire(id);
      });
    } catch (_) {
      if (id != null) _unpin(id);
      rethrow;
    }
  }

  Future<void> _retire(String id, {bool expireUnleased = false}) async {
    final current = _retiring[id];
    if (current != null) return current;
    // A viewport teardown must not spawn one crypto worker per media tile.
    final operation = _locked(
      (_) => _retirePresentation(id, expireUnleased: expireUnleased),
    );
    _retiring[id] = operation;
    try {
      await _track(operation);
    } finally {
      _retiring.remove(id);
    }
  }

  Future<void> _retirePresentation(
    String id, {
    bool expireUnleased = false,
  }) async {
    try {
      final file = _presentationFile(id);
      if (!await file.exists()) {
        _expiry.remove(id)?.cancel();
        _unleased.remove(id);
        return;
      }
      if (!await _matchesCanonicalCopy(id, file)) {
        throw StateError('Temporary media canonical validation failed');
      }
      if ((_pins[id] ?? 0) == 0 &&
          (expireUnleased || !_unleased.contains(id))) {
        await _removeTemporary(id);
      }
    } catch (_) {
      final failures = (_cleanupFailures[id] ?? 0) + 1;
      _cleanupFailures[id] = failures;
      if (!_closed && failures <= 3) {
        _scheduleExpiry(id);
      } else {
        _expiry.remove(id)?.cancel();
      }
      rethrow;
    }
  }

  void _unpin(String id) {
    final count = (_pins[id] ?? 1) - 1;
    if (count <= 0) {
      _pins.remove(id);
    } else {
      _pins[id] = count;
    }
  }

  void _scheduleExpiry(String id) {
    _expiry.remove(id)?.cancel();
    _expiry[id] = Timer(temporaryLifetime, () {
      if ((_pins[id] ?? 0) > 0) {
        _scheduleExpiry(id);
        return;
      }
      _retire(id, expireUnleased: true).catchError((Object _) {
        AppFileLogger.log('[media] temporary cleanup failed');
      });
    });
  }

  Future<void> _removeTemporary(String id) async {
    final file = _presentationFile(id);
    if (await file.exists()) await file.delete();
    _expiry.remove(id)?.cancel();
    _unleased.remove(id);
    _cleanupFailures.remove(id);
  }

  Future<void> deleteFile(
    String? path, {
    String? peerId,
    String? messageId,
  }) => _locked((db) async {
    final id = _id(path);
    if (id == null) return;
    if (peerId != null && messageId != null) {
      db.execute(
        'DELETE FROM media_references WHERE media_id=? AND owner=? AND (attachment=? OR attachment=?)',
        [id, peerId, messageId, '$messageId:thumbnail'],
      );
    } else {
      // Path-only retirement cannot select one of several unpublished imports.
      if (_hasLiveReference(db, id)) return;
      if (db.select('SELECT 1 FROM media_references WHERE media_id=? LIMIT 2', [
            id,
          ]).length >
          1) {
        return;
      }
      db.execute('DELETE FROM media_references WHERE media_id=?', [id]);
    }
    _queueGarbage(db, id);
    await _drainGarbage(db);
  });

  Future<void> deletePeer(String peerId) => _locked((db) async {
    final ids = db.select(
      'SELECT DISTINCT media_id FROM media_references WHERE owner=?',
      [peerId],
    );
    db.execute('DELETE FROM media_references WHERE owner=?', [peerId]);
    for (final row in ids) {
      _queueGarbage(db, row['media_id'] as String);
    }
    await _drainGarbage(db);
  });

  Future<void> clear() => _locked((db) async {
    db.execute('DELETE FROM media_references');
    for (final row in db.select('SELECT id FROM media_objects')) {
      _queueGarbage(db, row['id'] as String);
    }
    await _drainGarbage(db);
  });

  bool _hasLiveReference(Database db, String id) {
    if (db.select(
      'SELECT 1 FROM message_attachments WHERE media_id=? OR thumbnail_media_id=? LIMIT 1',
      [id, id],
    ).isNotEmpty) {
      return true;
    }
    if (db.select('SELECT 1 FROM avatar_references WHERE media_id=? LIMIT 1', [
      id,
    ]).isNotEmpty) {
      return true;
    }
    // Encrypted metadata includes avatars and durable outgoing operations. This
    // query is a DB reference lookup, never a filesystem ownership scan.
    final locator = paths.encode(_object(id).path)!;
    final absolute = _object(id).path;
    for (final table in [
      ('chat_summaries', 'last_message_json'),
      ('application_state_nodes', 'value_json'),
    ]) {
      if (db.select(
        "SELECT 1 FROM ${table.$1}, json_tree(${table.$2}) j WHERE j.type='text' AND (j.value=? OR j.value=?) LIMIT 1",
        [locator, absolute],
      ).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  void _queueGarbage(Database db, String id) {
    db.execute('INSERT OR IGNORE INTO media_gc VALUES (?)', [id]);
  }

  Future<void> _beginWrite(Database db) => _executeWrite(db, 'BEGIN IMMEDIATE');

  // Chat's SQL worker shares this database but not the in-isolate media lease.
  // Yield on writer contention even for single-statement journals. Retry only
  // the rejected SQL statement, never an import, encryption or source deletion.
  Future<void> _executeWrite(
    Database db,
    String statement, [
    List<Object?> parameters = const [],
  ]) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      try {
        db.execute(statement, parameters);
        return;
      } on SqliteException catch (error) {
        if ((error.resultCode != 5 && error.resultCode != 6) ||
            DateTime.now().isAfter(deadline)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }

  Future<int> _collectGarbage(
    Database db, {
    bool uncommittedOnly = false,
  }) async {
    var removed = 0;
    for (final row in db.select(
      'SELECT media_id FROM media_gc g WHERE NOT EXISTS (SELECT 1 FROM media_references r WHERE r.media_id=g.media_id) AND NOT EXISTS (SELECT 1 FROM message_attachments a WHERE a.media_id=g.media_id OR a.thumbnail_media_id=g.media_id) '
      '${uncommittedOnly ? 'AND NOT EXISTS (SELECT 1 FROM media_objects o WHERE o.id=g.media_id) ' : ''}LIMIT 64',
    )) {
      final id = row['media_id'] as String;
      await _beginWrite(db);
      try {
        if (_hasLiveReference(db, id) ||
            db.select(
              'SELECT 1 FROM media_references WHERE media_id=? LIMIT 1',
              [id],
            ).isNotEmpty) {
          // Keep the candidate: the last avatar/pending reference can disappear
          // in a later feature transaction, without a second delete request.
          db.execute('COMMIT');
          continue;
        }
        if ((_pins[id] ?? 0) > 0 || _opening.containsKey(id)) {
          db.execute('COMMIT');
          continue;
        }
        final file = _object(id);
        if (await file.exists()) await file.delete();
        final stage = File('${file.path}.stage');
        if (await stage.exists()) await stage.delete();
        await _removeTemporary(id);
        db.execute('DELETE FROM media_objects WHERE id=?', [id]);
        db.execute(
          'DELETE FROM media_derivations WHERE media_id=? OR source_media_id=?',
          [id, id],
        );
        db.execute('DELETE FROM media_legacy_sources WHERE object_id=?', [id]);
        db.execute('DELETE FROM media_gc WHERE media_id=?', [id]);
        db.execute('COMMIT');
        removed++;
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    }
    return removed;
  }

  Future<void> _drainGarbage(Database db) async {
    while (await _collectGarbage(db) > 0) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<String?> findThumbnail(String? sourcePath) => _locked((db) async {
    final source = _id(sourcePath);
    if (source == null) return null;
    for (final row in db.select(
      'SELECT media_id FROM media_derivations WHERE source_media_id=? AND version=1',
      [source],
    )) {
      final file = _object(row['media_id'] as String);
      if (await file.exists()) return file.path;
    }
    return null;
  });

  Future<void> linkThumbnail(String sourcePath, String thumbnailPath) =>
      _locked((db) async {
        final source = _id(sourcePath);
        final thumbnail = _id(thumbnailPath);
        if (source == null || thumbnail == null) return;
        db.execute('INSERT OR IGNORE INTO media_derivations VALUES (?, ?, 1)', [
          source,
          thumbnail,
        ]);
      });

  Future<void> _migrate(Database db) async {
    final media = Directory('${root.path}/media');
    // Resume committed per-source promotions before discovering new inputs.
    for (final row in db.select(
      'SELECT source, object_id FROM media_legacy_sources WHERE cleaned=0',
    )) {
      // A previous release could stop after committing the object/source but
      // before assigning orphan ownership. Resume that exact committed object.
      if (deferMigrationCleanup &&
          !_hasLiveReference(db, row['object_id'] as String)) {
        await _retainHistoricalMedia(
          db,
          row['source'] as String,
          row['object_id'] as String,
        );
      }
      await _cleanupSource(
        db,
        row['source'] as String,
        row['object_id'] as String,
        verifiedMigration: deferMigrationCleanup,
      );
    }
    final sources = <String, File>{};
    for (final sourceRoot in [root, ...historicalRoots]) {
      final sourceMedia = Directory('${sourceRoot.path}/media');
      if (!await sourceMedia.exists()) continue;
      await for (final entry in sourceMedia.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entry is Link) throw StateError('Ambiguous legacy media link');
        if (entry is File &&
            !entry.path.startsWith('${sourceMedia.path}/objects/') &&
            !entry.path.endsWith('.part')) {
          sources[entry.path] = entry;
        }
        if (sources.length > 100000) {
          throw StateError('Media inventory limit exceeded');
        }
      }
    }
    // Referenced legacy avatars/picker copies may live outside the active root.
    // Discovery is migration-only; normal reads use opaque IDs and the DB index.
    final references = <String>{};
    void collect(Object? value, {bool knownPath = false}) {
      if (value is String &&
          (knownPath ||
              value.startsWith(MediaPathCodec.prefix) ||
              value.contains('/media/') ||
              value.contains('/Documents/picked_images/'))) {
        references.add(value);
      }
      if (value is List) {
        for (final child in value) {
          collect(child);
        }
      }
      if (value is Map) {
        for (final entry in value.entries) {
          collect(
            entry.value,
            knownPath: const {
              'localFilePath',
              'thumbnailPath',
              'avatarPath',
              'local_avatar_path_v1',
            }.contains(entry.key),
          );
        }
      }
    }

    for (final row in db.select('SELECT payload_json FROM chat_messages')) {
      collect(jsonDecode(row['payload_json'] as String));
    }
    for (final row in db.select(
      'SELECT last_message_json FROM chat_summaries WHERE last_message_json IS NOT NULL',
    )) {
      collect(jsonDecode(row['last_message_json'] as String));
    }
    for (final row in db.select(
      "SELECT path, value_json FROM application_state_nodes WHERE kind='value'",
    )) {
      final nodePath = jsonDecode(row['path'] as String) as List;
      final known =
          const {
            'local_avatar_path_v1',
            'avatarPath',
            'localFilePath',
            'thumbnailPath',
          }.contains(nodePath.lastOrNull) ||
          (nodePath.contains('peer_avatars_v1') &&
              nodePath.lastOrNull == 'path');
      collect(jsonDecode(row['value_json'] as String), knownPath: known);
    }
    for (final reference in references) {
      if (reference.contains('/Documents/picked_images/')) continue;
      final resolved = paths.resolve(reference)!;
      if (resolved.startsWith('${media.path}/objects/')) continue;
      final file = File(resolved);
      if (await file.exists()) {
        sources[file.path] = file;
        continue;
      }
      // Rebase a surviving exact managed relative path across sandbox UUIDs.
      final marker = reference.lastIndexOf('/media/');
      final relative = reference.startsWith(MediaPathCodec.prefix)
          ? reference.substring(MediaPathCodec.prefix.length)
          : marker < 0
          ? null
          : reference.substring(marker + 7);
      if (relative == null || !relative.contains('/')) continue;
      final peer = relative.split('/').first;
      final name = relative.split('/').last;
      for (final directory
          in StorageServicePaths.legacyMediaCandidateDirectories(
            peerId: peer,
            previousPath: reference,
            currentMediaRoot: media.path,
          )) {
        final candidate = File('$directory/$name');
        if (await candidate.exists()) {
          sources[candidate.path] = candidate;
          break;
        }
      }
    }
    if (deferMigrationCleanup) {
      final content = <String, String>{};
      final manifest = <String, String>{};
      for (final entry in sources.values) {
        final marker = entry.path.lastIndexOf('/media/');
        final digest = (await sha256.bind(entry.openRead()).first).toString();
        manifest[entry.path] = digest;
        if (marker < 0) continue;
        final relative = entry.path.substring(marker + 7);
        if (content.containsKey(relative) && content[relative] != digest) {
          throw StateError('Ambiguous historical media content');
        }
        content[relative] = digest;
      }
      final frozen = db.select(
        "SELECT 1 FROM canonical_storage_sources WHERE source=? AND kind='media_inventory'",
        [media.path],
      ).isNotEmpty;
      await _beginWrite(db);
      try {
        if (!frozen) {
          for (final entry in manifest.entries) {
            db.execute(
              'INSERT INTO canonical_storage_sources VALUES (?, ?, ?, NULL, 0)',
              [entry.key, 'media_pending', entry.value],
            );
          }
          db.execute(
            'INSERT INTO canonical_storage_sources VALUES (?, ?, ?, NULL, 1)',
            [media.path, 'media_inventory', 'frozen'],
          );
        } else {
          for (final entry in manifest.entries) {
            final previous = db.select(
              "SELECT digest FROM canonical_storage_sources WHERE source=? AND kind='media_pending' AND cleaned=0",
              [entry.key],
            ).firstOrNull;
            if (previous == null || previous['digest'] != entry.value) {
              throw StateError('Frozen legacy media inventory changed');
            }
          }
          for (final row in db.select(
            "SELECT source FROM canonical_storage_sources WHERE kind='media_pending' AND cleaned=0",
          )) {
            if (!manifest.containsKey(row['source'])) {
              throw StateError('Frozen legacy media source is missing');
            }
          }
        }
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    }
    // Whole frozen file inventory, including sources already retired before a
    // restart. Count physical sources (shared objects can have several sources).
    var transferred = 0;
    var transferredBytes = 0;
    if (deferMigrationCleanup) {
      final restored = db
          .select(
            'SELECT count(*) AS files, coalesce(sum(o.size),0) AS bytes '
            'FROM canonical_storage_sources s '
            'JOIN media_legacy_sources l ON l.source=s.source '
            'JOIN media_objects o ON o.id=l.object_id '
            "WHERE s.kind='media_pending' AND s.cleaned=1 AND l.cleaned=1",
          )
          .single;
      transferred = restored['files'] as int;
      transferredBytes = restored['bytes'] as int;
    }
    final sizes = <String, int>{};
    for (final entry in sources.values) {
      sizes[entry.path] = await entry.length();
    }
    final totalFiles = transferred + sources.length;
    final totalBytes =
        transferredBytes + sizes.values.fold<int>(0, (a, b) => a + b);
    void publishFiles() => onMigrationProgress?.call(
      StorageMigrationProgress(
        StorageMigrationStage.transfer,
        mediaFiles: transferred,
        mediaTotalFiles: totalFiles,
        mediaBytes: transferredBytes,
        mediaTotalBytes: totalBytes,
        byteFraction: totalBytes == 0 ? 1 : transferredBytes / totalBytes,
      ),
    );
    publishFiles();
    for (final entry in sources.values) {
      final marker = entry.path.lastIndexOf('/media/');
      final relative = marker < 0
          ? entry.uri.pathSegments.last
          : entry.path.substring(marker + 7);
      final parts = relative.split('/');
      final target = await _import(db, entry, parts.first, '', parts.last);
      onMigrationCheckpoint?.call('media_encrypted');
      final id = _id(target)!;
      if (deferMigrationCleanup) {
        final expected = db.select(
          "SELECT digest FROM canonical_storage_sources WHERE source=? AND kind='media_pending'",
          [entry.path],
        ).single['digest'];
        final imported = db.select(
          'SELECT digest FROM media_objects WHERE id=?',
          [id],
        ).single['digest'];
        if (expected != imported) {
          throw StateError('Legacy media changed since frozen inventory');
        }
      }
      final locator = paths.encode(target)!;
      final aliases = {entry.path, '${MediaPathCodec.prefix}$relative'};
      final encodedRelative = jsonEncode(relative);
      final needle = encodedRelative.substring(1, encodedRelative.length - 1);
      await _beginWrite(db);
      try {
        for (final row in db.select(
          'SELECT id, payload_json FROM chat_messages WHERE instr(payload_json, ?) > 0',
          [needle],
        )) {
          final value = _replace(
            jsonDecode(row['payload_json'] as String),
            aliases,
            relative,
            locator,
          );
          final encoded = jsonEncode(value);
          if (encoded != row['payload_json']) {
            db.execute('UPDATE chat_messages SET payload_json=? WHERE id=?', [
              encoded,
              row['id'],
            ]);
          }
        }
        for (final row in db.select(
          'SELECT peer_id, last_message_json FROM chat_summaries WHERE instr(last_message_json, ?) > 0',
          [needle],
        )) {
          final value = _replace(
            jsonDecode(row['last_message_json'] as String),
            aliases,
            relative,
            locator,
          );
          db.execute(
            'UPDATE chat_summaries SET last_message_json=? WHERE peer_id=?',
            [jsonEncode(value), row['peer_id']],
          );
        }
        for (final row in db.select(
          "SELECT box, path, value_json FROM application_state_nodes WHERE kind='value' AND instr(value_json, ?) > 0",
          [needle],
        )) {
          final value = _replace(
            jsonDecode(row['value_json'] as String),
            aliases,
            relative,
            locator,
          );
          db.execute(
            'UPDATE application_state_nodes SET value_json=? WHERE box=? AND path=?',
            [jsonEncode(value), row['box'], row['path']],
          );
        }
        db.execute(
          'INSERT INTO media_legacy_sources(source, object_id) VALUES (?, ?) ON CONFLICT(source) DO UPDATE SET object_id=excluded.object_id',
          [entry.path, id],
        );
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      if (deferMigrationCleanup && !_hasLiveReference(db, id)) {
        // Historical files can outlive deleted messages or replaced avatars.
        // Preserve their authenticated bytes without blocking unrelated chats.
        await _retainHistoricalMedia(db, entry.path, id);
      }
      onMigrationCheckpoint?.call('references_migrated');
      await _cleanupSource(
        db,
        entry.path,
        id,
        verifiedMigration: deferMigrationCleanup,
      );
      onMigrationCheckpoint?.call('media_source_deleted');
      transferred++;
      transferredBytes += sizes[entry.path]!;
      publishFiles();
    }
    final emptyCandidates = <Directory>[];
    await for (final entry in media.list(recursive: true, followLinks: false)) {
      if (entry is Directory &&
          entry.path != '${media.path}/objects' &&
          !entry.path.startsWith('${media.path}/objects/')) {
        emptyCandidates.add(entry);
      }
    }
    emptyCandidates.sort((a, b) => b.path.length.compareTo(a.path.length));
    for (final directory in emptyCandidates) {
      if (await directory.exists() && await directory.list().isEmpty) {
        await directory.delete();
      }
    }
  }

  List<Directory> get _pickerRoots => [root, ...historicalRoots]
      .map(
        (source) => StorageServicePaths.iosContainerForMediaRoot(
          '${source.path}/media',
        ),
      )
      .whereType<String>()
      .toSet()
      .map((container) => Directory('$container/Documents/picked_images'))
      .toList();

  Future<bool> _ownedPickerSource(
    String source, {
    bool allowMissing = false,
  }) async {
    final picker = _pickerRoots
        .where((directory) => directory.path == File(source).parent.path)
        .firstOrNull;
    if (picker == null || File(source).parent.path != picker.path) return false;
    final type = await FileSystemEntity.type(source, followLinks: false);
    if (type != FileSystemEntityType.file &&
        !(allowMissing && type == FileSystemEntityType.notFound)) {
      return false;
    }
    // Reject symlinked Documents/picker parents too.
    for (final directory in [picker, picker.parent]) {
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
    }
    return true;
  }

  bool _referencesPickerSource(Database db, String source) {
    final name = File(source).uri.pathSegments.last;
    for (final table in [
      ('chat_messages', 'payload_json'),
      ('chat_summaries', 'last_message_json'),
      ('application_state_nodes', 'value_json'),
    ]) {
      if (db.select(
        "SELECT 1 FROM ${table.$1}, json_tree(${table.$2}) j "
        "WHERE j.type='text' AND (j.value=? OR "
        "substr(j.value, -?)=?) LIMIT 1",
        [
          source,
          '/Documents/picked_images/$name'.length,
          '/Documents/picked_images/$name',
        ],
      ).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  /// Called by Chat after its durable queued message commit. Failure leaves a
  /// restartable journal, never turns a committed send into a failed transfer.
  Future<void> cleanupPickedMedia() => _locked((db) => _cleanupPickedMedia(db));

  Future<void> _cleanupPickedMedia(
    Database db, {
    int limit = 4096,
    int? maxBytes,
  }) async {
    // Durable Chat/application references take ownership after publication.
    // Failed sends retain their existing encrypted recovery evidence.
    // sdk-picker-v1 sorts before legacy picker in descending attachment order;
    // old archives must not starve new committed handoffs in this bounded pass.
    for (final row in db.select(
      "SELECT attachment, media_id FROM media_references WHERE owner='_migration_recovery' "
      "AND (attachment GLOB 'picker:*' OR attachment GLOB 'sdk-picker-v1:*') "
      "ORDER BY attachment DESC LIMIT ?",
      [limit],
    )) {
      final id = row['media_id'] as String;
      await _beginWrite(db);
      try {
        // Recheck ownership after acquiring the writer; waiting must not make
        // an earlier live-reference observation authorize recovery deletion.
        if (_hasLiveReference(db, id)) {
          db.execute(
            "DELETE FROM media_references WHERE owner='_migration_recovery' AND attachment=?",
            [row['attachment']],
          );
        }
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    }
    var bytes = 0;
    for (final row in db.select(
      "SELECT source, object_id FROM media_legacy_sources "
      "WHERE cleaned=0 AND instr(source, '/Documents/picked_images/')>0 LIMIT ?",
      [limit],
    )) {
      final source = row['source'] as String;
      if (await File(source).exists()) {
        if (maxBytes != null) {
          final size = await File(source).length();
          if (bytes + size > maxBytes) continue;
          bytes += size;
        }
        await _cleanupSource(db, source, row['object_id'] as String);
      } else {
        db.execute('UPDATE media_legacy_sources SET cleaned=1 WHERE source=?', [
          source,
        ]);
      }
    }
  }

  // Unlinked picker originals must remain recoverable, but must not prevent
  // unrelated private storage from becoming ready. Never archive a source that
  // is still named by durable message or application state.
  Future<bool> _archiveUnreferencedPicker(Database db, File file) async {
    if (!await _ownedPickerSource(file.path) ||
        _referencesPickerSource(db, file.path)) {
      return false;
    }
    // Existing historical bytes are streamed through the media owner. Runtime
    // SDK handoff quotas must not reject a large pre-existing original.
    final reference = 'picker:${sha256.convert(utf8.encode(file.path))}';
    final target = await _import(
      db,
      file,
      '_migration_recovery',
      reference,
      file.uri.pathSegments.last,
    );
    final id = _id(target)!;
    await _beginWrite(db);
    try {
      db.execute(
        'INSERT INTO media_legacy_sources(source, object_id, cleaned) '
        'VALUES (?, ?, 0) ON CONFLICT(source) DO UPDATE SET '
        'object_id=excluded.object_id, cleaned=0',
        [file.path, id],
      );
      db.execute(
        "UPDATE media_picker_inventory SET state='promoted' WHERE source=?",
        [file.path],
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    // The durable recovery reference survives a crash before source cleanup.
    await _cleanupSource(db, file.path, id, verifiedPickerMigration: true);
    _recordMigrationRecovery(DiagnosticCheckpoint.mediaPickerMigration);
    return true;
  }

  void _recordMigrationRecovery(DiagnosticCheckpoint checkpoint) {
    AppFileLogger.context.event(
      DiagnosticEventCode.migrationRecovery,
      DiagnosticComponent.storage,
      DiagnosticStage.recovery,
      DiagnosticResult.success,
      reason: DiagnosticReason.mediaArchived,
      checkpoint: checkpoint,
      count: 1,
    );
  }

  Future<void> _retainHistoricalMedia(
    Database db,
    String source,
    String id,
  ) async {
    final object = db.select('SELECT filename FROM media_objects WHERE id=?', [
      id,
    ]).firstOrNull;
    if (object == null) throw StateError('Media migration object is missing');
    await _executeWrite(
      db,
      'INSERT OR IGNORE INTO media_references VALUES (?, ?, ?, ?, ?)',
      [
        '_migration_recovery',
        'legacy:${sha256.convert(utf8.encode(source))}',
        id,
        object['filename'],
        'recovery_evidence',
      ],
    );
    _recordMigrationRecovery(DiagnosticCheckpoint.mediaLegacyMigration);
  }

  Future<void> _migratePickedImages(Database db) async {
    for (final picker in _pickerRoots) {
      await _migratePickerDirectory(db, picker);
    }
  }

  Future<void> _migratePickerDirectory(Database db, Directory picker) async {
    if (!await picker.exists()) return;
    final inventory = <File>[];
    // Inventory first; unknown originals are recovery input, never blanket GC.
    await for (final entry in picker.list(followLinks: false)) {
      if (entry is! File || !await _ownedPickerSource(entry.path)) continue;
      if (inventory.length >= 100000) {
        throw StateError('Picker inventory limit exceeded');
      }
      inventory.add(entry);
      db.execute(
        'INSERT INTO media_picker_inventory VALUES (?, ?, ?) '
        'ON CONFLICT(source) DO UPDATE SET size=excluded.size, state=excluded.state',
        [entry.path, await entry.length(), 'inventoried'],
      );
    }
    final pickedName = RegExp(
      r'^image_[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}_[0-9]+\.(?:jpeg|jpg|png|heic|mp4|mov)$',
    );
    for (final file in inventory) {
      if (await _promoteReferencedPicker(db, file)) continue;
      final name = file.uri.pathSegments.last;
      final size = await file.length();
      final owners = pickedName.hasMatch(name) && size > 0
          ? db.select(
              "SELECT id, peer_id, message_id, payload_json FROM chat_messages "
              "WHERE json_extract(payload_json, '\$.incoming')=0 "
              "AND json_extract(payload_json, '\$.fileName')=? "
              "AND json_extract(payload_json, '\$.fileSizeBytes')=?",
              [name, size],
            )
          : <Row>[];
      if (owners.isEmpty) {
        if (await _archiveUnreferencedPicker(db, file)) continue;
        db.execute('UPDATE media_picker_inventory SET state=? WHERE source=?', [
          'unknown',
          file.path,
        ]);
        continue;
      }
      final digest = await Isolate.run(
        () async => (await sha256.bind(file.openRead()).first).toString(),
      );
      var conflict = false;
      for (final owner in owners) {
        final payload = jsonDecode(owner['payload_json'] as String) as Map;
        final existing = paths.resolve(payload['localFilePath'] as String?);
        if (existing == null ||
            !await File(existing).exists() ||
            existing == file.path) {
          continue;
        }
        final id = _id(existing);
        final matches = id == null
            ? await Isolate.run(
                () async =>
                    await File(existing).length() == size &&
                    (await sha256.bind(File(existing).openRead()).first)
                            .toString() ==
                        digest,
              )
            : db.select('SELECT digest FROM media_objects WHERE id=?', [
                        id,
                      ]).firstOrNull?['digest'] ==
                      digest &&
                  await _matchesSource(file, id, digest);
        if (!matches) conflict = true;
      }
      if (conflict) {
        // Preserve the current canonical attachment and archive the distinct
        // original separately if no durable source path still points to it.
        if (await _archiveUnreferencedPicker(db, file)) continue;
        db.execute('UPDATE media_picker_inventory SET state=? WHERE source=?', [
          'blocked',
          file.path,
        ]);
        continue;
      }
      final target = await _import(
        db,
        file,
        owners.first['peer_id'] as String,
        '',
        name,
      );
      final id = _id(target)!;
      final locator = paths.encode(target)!;
      await _beginWrite(db);
      try {
        for (final owner in owners) {
          db.execute(
            "UPDATE chat_messages SET payload_json=json_set(payload_json, "
            "'\$.localFilePath', ?) WHERE id=?",
            [locator, owner['id']],
          );
          db.execute(
            "UPDATE chat_summaries SET last_message_json=json_set(last_message_json, "
            "'\$.localFilePath', ?) WHERE peer_id=? AND "
            "json_extract(last_message_json, '\$.id')=?",
            [locator, owner['peer_id'], owner['message_id']],
          );
        }
        // Handoff any durable pending-operation paths alongside attachments.
        final suffix = '/Documents/picked_images/$name';
        Object? rebase(Object? value) {
          if (value is String && value.endsWith(suffix)) return locator;
          if (value is List) return value.map(rebase).toList();
          if (value is Map) return value.map((k, v) => MapEntry(k, rebase(v)));
          return value;
        }

        for (final row in db.select(
          "SELECT box, path, value_json FROM application_state_nodes "
          "WHERE kind='value' AND instr(value_json, ?)>0",
          [name],
        )) {
          db.execute(
            'UPDATE application_state_nodes SET value_json=? WHERE box=? AND path=?',
            [
              jsonEncode(rebase(jsonDecode(row['value_json'] as String))),
              row['box'],
              row['path'],
            ],
          );
        }
        db.execute(
          'INSERT INTO media_legacy_sources VALUES (?, ?, 0) '
          'ON CONFLICT(source) DO UPDATE SET object_id=excluded.object_id, cleaned=0',
          [file.path, id],
        );
        db.execute('UPDATE media_picker_inventory SET state=? WHERE source=?', [
          'promoted',
          file.path,
        ]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      // Link publication completes during _rebuildAttachments. The source
      // remains until that durable step has finished.
      db.execute(
        "UPDATE media_picker_inventory SET state='cleaned' WHERE source=? "
        "AND EXISTS(SELECT 1 FROM media_legacy_sources WHERE source=? AND cleaned=1)",
        [file.path, file.path],
      );
    }
  }

  Future<bool> _promoteReferencedPicker(Database db, File file) async {
    if (!_referencesPickerSource(db, file.path)) return false;
    final name = file.uri.pathSegments.last;
    final target = await _import(db, file, '_migration_recovery', '', name);
    final id = _id(target)!;
    final locator = paths.encode(target)!;
    final suffix = '/Documents/picked_images/$name';
    Object? replace(Object? value) {
      if (value is String && value.endsWith(suffix)) return locator;
      if (value is List) return value.map(replace).toList();
      if (value is Map) return value.map((k, v) => MapEntry(k, replace(v)));
      return value;
    }

    await _beginWrite(db);
    try {
      for (final row in db.select(
        'SELECT id, payload_json FROM chat_messages WHERE instr(payload_json, ?)>0',
        [name],
      )) {
        db.execute('UPDATE chat_messages SET payload_json=? WHERE id=?', [
          jsonEncode(replace(jsonDecode(row['payload_json'] as String))),
          row['id'],
        ]);
      }
      for (final row in db.select(
        'SELECT peer_id, last_message_json FROM chat_summaries WHERE instr(last_message_json, ?)>0',
        [name],
      )) {
        db.execute(
          'UPDATE chat_summaries SET last_message_json=? WHERE peer_id=?',
          [
            jsonEncode(replace(jsonDecode(row['last_message_json'] as String))),
            row['peer_id'],
          ],
        );
      }
      for (final row in db.select(
        "SELECT box, path, value_json FROM application_state_nodes WHERE kind='value' AND instr(value_json, ?)>0",
        [name],
      )) {
        db.execute(
          'UPDATE application_state_nodes SET value_json=? WHERE box=? AND path=?',
          [
            jsonEncode(replace(jsonDecode(row['value_json'] as String))),
            row['box'],
            row['path'],
          ],
        );
      }
      db.execute(
        'INSERT INTO media_legacy_sources VALUES (?, ?, 0) ON CONFLICT(source) DO UPDATE SET object_id=excluded.object_id, cleaned=0',
        [file.path, id],
      );
      db.execute(
        "UPDATE media_picker_inventory SET state='promoted' WHERE source=?",
        [file.path],
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    await _cleanupSource(db, file.path, id, verifiedPickerMigration: true);
    return true;
  }

  Future<void> _migrateEmbeddedMessages(Database db) async {
    final rows = db.select(
      "SELECT id, peer_id, message_id, length(json_extract(payload_json, '\$.fileDataBase64')) AS encoded_length, json_extract(payload_json, '\$.localFilePath') AS path, json_extract(payload_json, '\$.fileName') AS filename FROM chat_messages WHERE COALESCE(json_extract(payload_json, '\$.fileDataBase64'), '') != ''",
    );
    for (final row in rows) {
      final raw = row['path'] as String?;
      final existing = paths.resolve(raw);
      String? locator;
      if (existing != null &&
          _id(existing) != null &&
          await File(existing).exists()) {
        locator = paths.encode(existing);
      } else {
        // A malformed/oversized attachment must not block the other messages.
        // Keep decoding bounded and let disk/key/integrity failures propagate.
        final encoded = (row['encoded_length'] as int) > 12 * 1024 * 1024
            ? null
            : db.select(
                "SELECT json_extract(payload_json, '\$.fileDataBase64') AS bytes FROM chat_messages WHERE id=?",
                [row['id']],
              ).single['bytes'];
        final bytes = _decodeLegacyBytes(
          encoded,
          8 * 1024 * 1024,
          DiagnosticCheckpoint.mediaEmbeddedMessages,
        );
        if (bytes != null) {
          final stage = File(
            '${_temporary!.path}/${EncryptedMediaFormat.randomId()}.stage',
          );
          try {
            await stage.writeAsBytes(bytes, flush: true);
            locator = paths.encode(
              await _import(
                db,
                stage,
                row['peer_id'] as String,
                row['message_id'] as String,
                row['filename'] as String? ?? 'attachment',
              ),
            );
          } finally {
            if (await stage.exists()) await stage.delete();
          }
        }
      }
      await _beginWrite(db);
      try {
        db.execute(
          "UPDATE chat_messages SET payload_json=json_set(payload_json, '\$.localFilePath', ?, '\$.fileDataBase64', NULL) WHERE id=?",
          [locator, row['id']],
        );
        db.execute(
          "UPDATE chat_summaries SET last_message_json=json_set(last_message_json, '\$.localFilePath', ?, '\$.fileDataBase64', NULL) WHERE peer_id=? AND json_extract(last_message_json, '\$.id')=?",
          [locator, row['peer_id'], row['message_id']],
        );
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    }
  }

  Future<void> _migrateEmbeddedAvatars(Database db) async {
    final rows = db.select(
      "SELECT path, value_json FROM application_state_nodes WHERE box='peerlink.settings' AND kind='value'",
    );
    for (final row in rows) {
      final path = List<Object?>.from(
        jsonDecode(row['path'] as String) as List,
      );
      final isLocal =
          path.length == 1 && path.last == 'local_avatar_bytes_b64_v1';
      final isPeer =
          path.length == 3 &&
          path.first == 'peer_avatars_v1' &&
          path.last == 'embeddedBytesBase64';
      if (!isLocal && !isPeer) continue;
      final encoded = jsonDecode(row['value_json'] as String);
      if (encoded == null || encoded == '') continue;
      final destinationPath = jsonEncode(
        isLocal ? ['local_avatar_path_v1'] : [path[0], path[1], 'path'],
      );
      final current = db.select(
        "SELECT value_json FROM application_state_nodes WHERE box='peerlink.settings' AND path=?",
        [destinationPath],
      ).firstOrNull;
      final raw = current == null
          ? null
          : jsonDecode(current['value_json'] as String);
      final resolved = raw is String ? paths.resolve(raw) : null;
      String? locator;
      if (resolved != null &&
          _id(resolved) != null &&
          await File(resolved).exists()) {
        // The existing validated primary object remains authoritative; an old
        // embedded backup never overwrites it.
        await _decryptWorker(
          resolved,
          null,
          _id(resolved)!,
          List<int>.from(_key!),
          nativeCrypto,
        );
        locator = paths.encode(resolved);
      } else {
        final bytes = _decodeLegacyBytes(
          encoded,
          1024 * 1024,
          DiagnosticCheckpoint.mediaEmbeddedAvatars,
        );
        if (bytes != null) {
          final stage = File(
            '${_temporary!.path}/${EncryptedMediaFormat.randomId()}.stage',
          );
          try {
            await stage.writeAsBytes(bytes, flush: true);
            locator = paths.encode(
              await _import(
                db,
                stage,
                '_avatars',
                isLocal ? 'legacy-local-avatar' : '${path[1]}',
                'avatar',
              ),
            );
          } finally {
            if (await stage.exists()) await stage.delete();
          }
        }
      }
      await _beginWrite(db);
      try {
        db.execute(
          "INSERT OR REPLACE INTO application_state_nodes VALUES ('peerlink.settings', ?, 'value', ?)",
          [destinationPath, jsonEncode(locator)],
        );
        db.execute(
          "DELETE FROM application_state_nodes WHERE box='peerlink.settings' AND path=?",
          [row['path']],
        );
        // Committed avatar metadata is reference truth; migration-only aliases
        // must not become permanent unpublished-import owners.
        db.execute(
          'DELETE FROM media_references WHERE owner=? AND attachment=?',
          ['_avatars', isLocal ? 'legacy-local-avatar' : '${path[1]}'],
        );
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    }
  }

  Uint8List? _decodeLegacyBytes(
    Object? encoded,
    int maxBytes,
    DiagnosticCheckpoint checkpoint,
  ) {
    Uint8List? bytes;
    if (encoded is String && encoded.length <= ((maxBytes + 2) ~/ 3) * 4) {
      try {
        bytes = base64Decode(encoded);
      } on FormatException {
        // Only invalid source content is skipped, never storage/crypto errors.
      }
    }
    if (bytes != null && bytes.isNotEmpty && bytes.length <= maxBytes) {
      return bytes;
    }
    AppFileLogger.context.event(
      DiagnosticEventCode.migrationRecovery,
      DiagnosticComponent.storage,
      DiagnosticStage.recovery,
      DiagnosticResult.success,
      reason: DiagnosticReason.migrationRecordSkipped,
      checkpoint: checkpoint,
      count: 1,
    );
    return null;
  }

  Object? _replace(
    Object? value,
    Set<String> aliases,
    String relative,
    String locator,
  ) {
    if (value is String &&
        (aliases.contains(value) || value.endsWith('/media/$relative'))) {
      return locator;
    }
    if (value is List) {
      return value.map((v) => _replace(v, aliases, relative, locator)).toList();
    }
    if (value is Map) {
      return value.map(
        (k, v) => MapEntry(k, _replace(v, aliases, relative, locator)),
      );
    }
    return value;
  }

  Future<void> _cleanupSource(
    Database db,
    String source,
    String id, {
    bool verifiedPickerMigration = false,
    bool verifiedMigration = false,
  }) async {
    if (deferMigrationCleanup &&
        !verifiedPickerMigration &&
        !verifiedMigration) {
      return;
    }
    if (verifiedMigration &&
        !_hasLiveReference(db, id) &&
        db.select(
          "SELECT 1 FROM media_references WHERE owner='_migration_recovery' "
          "AND media_id=? AND object_kind='recovery_evidence' LIMIT 1",
          [id],
        ).isEmpty) {
      throw StateError('Legacy media has no durable consumer');
    }
    if (verifiedMigration) {
      final marker = source.lastIndexOf('/media/');
      final relative = marker < 0 ? null : source.substring(marker + 7);
      for (final table in [
        ('chat_messages', 'payload_json'),
        ('chat_summaries', 'last_message_json'),
        ('application_state_nodes', 'value_json'),
      ]) {
        if (db.select(
          "SELECT 1 FROM ${table.$1}, json_tree(${table.$2}) j "
          "WHERE j.type='text' AND (j.value=? OR j.value=?) LIMIT 1",
          [
            source,
            relative == null ? source : '${MediaPathCodec.prefix}$relative',
          ],
        ).isNotEmpty) {
          throw StateError('Legacy media still has source consumers');
        }
      }
    }
    final managed = [
      root,
      ...historicalRoots,
      ..._pickerRoots,
    ].where((directory) => source.startsWith('${directory.path}/')).firstOrNull;
    if (managed != null && await File(source).exists()) {
      var parent = File(source).parent;
      while (true) {
        if (await FileSystemEntity.type(parent.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          throw StateError('Legacy media cleanup parent changed');
        }
        if (parent.path == managed.path) break;
        parent = parent.parent;
      }
    }
    if (source.contains('/Documents/picked_images/')) {
      if (!await _ownedPickerSource(source, allowMissing: true) ||
          (!_hasLiveReference(db, id) &&
              db.select(
                "SELECT 1 FROM media_references WHERE "
                "owner='_migration_recovery' AND media_id=? LIMIT 1",
                [id],
              ).isEmpty) ||
          _referencesPickerSource(db, source)) {
        return;
      }
    }
    final key = List<int>.from(_key!);
    final object = _object(id).path;
    final row = db.select('SELECT digest, size FROM media_objects WHERE id=?', [
      id,
    ]).firstOrNull;
    if (row == null) throw StateError('Media migration object is missing');
    final digest = await _decryptWorker(
      object,
      null,
      id,
      key,
      nativeCrypto,
      expectedSize: row['size'] as int,
    );
    if (row['digest'] != digest) {
      throw StateError('Media migration validation failed');
    }
    final file = File(source);
    if (await file.exists()) {
      if (await FileSystemEntity.type(source, followLinks: false) !=
          FileSystemEntityType.file) {
        throw StateError('Legacy media source changed type');
      }
      // Compare the source against authenticated read-back without allocating
      // another full-sized plaintext or ciphertext validation file.
      if (await file.length() != row['size'] ||
          (await sha256.bind(file.openRead()).first).toString() != digest) {
        throw StateError('Legacy media changed after promotion');
      }
      final owned =
          source.startsWith('${root.path}/') ||
          historicalRoots.any(
            (directory) => source.startsWith('${directory.path}/media/'),
          ) ||
          source.contains('/Documents/picked_images/') ||
          RegExp(
            r'/\.?peerlink(?:\.pre-migration-v[12])?/media/',
          ).hasMatch(source) ||
          source.contains('/cache/file_picker/');
      if (source.contains('/Documents/picked_images/')) {
        // Recheck durable ownership after the worker validation. Keep writers
        // excluded only for the final delete/journal commit, not encryption.
        await _beginWrite(db);
        try {
          if (!await _ownedPickerSource(source) ||
              (!_hasLiveReference(db, id) &&
                  db.select(
                    "SELECT 1 FROM media_references WHERE "
                    "owner='_migration_recovery' AND media_id=? LIMIT 1",
                    [id],
                  ).isEmpty) ||
              _referencesPickerSource(db, source)) {
            db.execute('COMMIT');
            return;
          }
          await file.delete();
          await _markSourceCleaned(db, source);
          db.execute('COMMIT');
        } catch (_) {
          db.execute('ROLLBACK');
          rethrow;
        }
        return;
      }
      if (!owned) throw StateError('Legacy media ownership is unproven');
      onMigrationCheckpoint?.call('before_media_source_unlink');
      await file.delete();
      onMigrationCheckpoint?.call('after_media_source_unlink');
    }
    await _markSourceCleaned(db, source);
  }

  Future<void> _markSourceCleaned(Database db, String source) async {
    final ownTransaction = db.autocommit;
    if (ownTransaction) await _beginWrite(db);
    try {
      db.execute('UPDATE media_legacy_sources SET cleaned=1 WHERE source=?', [
        source,
      ]);
      if (db
          .select(
            "SELECT 1 FROM sqlite_master WHERE name='canonical_storage_sources'",
          )
          .isNotEmpty) {
        db.execute(
          "UPDATE canonical_storage_sources SET cleaned=1 WHERE source=? AND kind='media_pending'",
          [source],
        );
      }
      if (source.contains('/Documents/picked_images/')) {
        db.execute(
          "UPDATE media_picker_inventory SET state='cleaned' WHERE source=?",
          [source],
        );
      }
      if (ownTransaction) db.execute('COMMIT');
    } catch (_) {
      if (ownTransaction && !db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Foreground relocation validation only. Reuses PLM1 authentication without
  /// initialize, GC, migration, plaintext output or changing domain references.
  Future<void> verifyRelocatedContents() => _locked((db) async {
    final encodedKey = await secrets.read(keyName);
    if (encodedKey == null) throw StateError('Media key unavailable');
    final key = base64Decode(encodedKey);
    if (key.length != 32) throw StateError('Invalid media key');
    final statement = db.prepare('SELECT id, digest, size FROM media_objects');
    try {
      final rows = statement.selectCursor();
      while (rows.moveNext()) {
        final row = rows.current;
        final id = row['id'] as String;
        if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
          throw StateError('Invalid media object');
        }
        final object = _object(id);
        if (await object.resolveSymbolicLinks() != object.absolute.path) {
          throw StateError('Unsafe media object');
        }
        final digest = await _decryptWorker(
          object.path,
          null,
          id,
          key,
          nativeCrypto,
          expectedSize: row['size'] as int,
        );
        if (digest != row['digest']) {
          throw StateError('Media index validation failed');
        }
      }
    } finally {
      statement.close();
    }
    for (final query in [
      'SELECT media_id FROM media_references',
      'SELECT media_id FROM avatar_references',
      'SELECT media_id FROM message_attachments WHERE media_id IS NOT NULL',
      'SELECT thumbnail_media_id AS media_id FROM message_attachments WHERE thumbnail_media_id IS NOT NULL',
      'SELECT source_media_id AS media_id FROM media_derivations',
      'SELECT media_id FROM media_derivations',
    ]) {
      if (db
          .select(
            'SELECT 1 FROM ($query) r LEFT JOIN media_objects o ON o.id=r.media_id WHERE o.id IS NULL LIMIT 1',
          )
          .isNotEmpty) {
        throw StateError('Canonical media reference validation failed');
      }
    }
    // Durable GC candidates are data, not active writers. Preserve their rows
    // with the rest of SQLCipher; relocation must not run GC or drop them.
    if (db
        .select(
          "SELECT 1 FROM media_picker_inventory WHERE state NOT IN ('promoted','cleaned') LIMIT 1",
        )
        .isNotEmpty) {
      throw StateError('Media relocation requires quiescence');
    }
  });

  Future<({int recoverable, int missing, int ambiguous})>
  validateMigration() => _locked((db) async {
    // Historical orphans retain encrypted recovery ownership. Only redundant
    // archive references retire; runtime SDK handoffs keep their own quota.
    for (final row in db.select(
      "SELECT attachment, media_id FROM media_references "
      "WHERE owner='_migration_recovery' "
      "AND attachment NOT GLOB 'sdk-picker-v1:*'",
    )) {
      if (!_hasLiveReference(db, row['media_id'] as String)) {
        continue;
      }
      db.execute(
        "DELETE FROM media_references WHERE owner='_migration_recovery' AND attachment=?",
        [row['attachment']],
      );
    }
    final objects = db.select('SELECT id, digest, size FROM media_objects');
    var validated = 0;
    var validatedBytes = 0;
    final validationBytes = objects.fold<int>(
      0,
      (sum, row) => sum + (row['size'] as int),
    );
    onMigrationProgress?.call(
      StorageMigrationProgress(
        StorageMigrationStage.validation,
        total: objects.length,
        byteFraction: validationBytes == 0 ? 1 : 0,
      ),
    );
    for (final row in objects) {
      final id = row['id'] as String;
      final digest = await _decryptWorker(
        _object(id).path,
        null,
        id,
        List<int>.from(_key!),
        nativeCrypto,
        expectedSize: row['size'] as int,
      );
      if (digest != row['digest']) {
        throw StateError('Canonical media validation failed');
      }
      validatedBytes += row['size'] as int;
      onMigrationProgress?.call(
        StorageMigrationProgress(
          StorageMigrationStage.validation,
          completed: ++validated,
          total: objects.length,
          byteFraction: validationBytes == 0
              ? 1
              : validatedBytes / validationBytes,
        ),
      );
    }
    onMigrationProgress?.call(
      const StorageMigrationProgress(StorageMigrationStage.validation),
    );
    for (final table in ['media_references', 'avatar_references']) {
      if (db
          .select(
            'SELECT 1 FROM $table r LEFT JOIN media_objects o ON o.id=r.media_id WHERE o.id IS NULL LIMIT 1',
          )
          .isNotEmpty) {
        throw StateError('Canonical media reference validation failed');
      }
    }
    final ambiguous =
        db
                .select(
                  "SELECT count(*) AS n FROM media_picker_inventory WHERE state NOT IN ('promoted','cleaned')",
                )
                .single['n']
            as int;
    final recoverable =
        db
                .select(
                  'SELECT count(DISTINCT object_id) AS n FROM media_legacy_sources',
                )
                .single['n']
            as int;
    final missing =
        db
                .select(
                  "SELECT count(*) AS n FROM chat_messages m WHERE json_extract(payload_json,'\$.fileName') IS NOT NULL AND NOT EXISTS (SELECT 1 FROM message_attachments a WHERE a.peer_id=m.peer_id AND a.message_id=m.message_id AND a.media_id IS NOT NULL)",
                )
                .single['n']
            as int;
    return (recoverable: recoverable, missing: missing, ambiguous: ambiguous);
  });

  Future<void> finishMigrationCleanup() => _locked((db) async {
    deferMigrationCleanup = false;
    final sources = db.select(
      'SELECT source, object_id FROM media_legacy_sources WHERE cleaned=0',
    );
    var cleaned = 0;
    onMigrationProgress?.call(
      StorageMigrationProgress(
        StorageMigrationStage.cleanup,
        total: sources.length,
      ),
    );
    for (final row in sources) {
      await _cleanupSource(
        db,
        row['source'] as String,
        row['object_id'] as String,
      );
      onMigrationCheckpoint?.call('media_source_deleted');
      onMigrationProgress?.call(
        StorageMigrationProgress(
          StorageMigrationStage.cleanup,
          completed: ++cleaned,
          total: sources.length,
        ),
      );
    }
  });

  /// The current leased runtime is canonical temporary state, not legacy input.
  Directory? get migrationTemporaryRuntime => _temporary;

  Future<void> dispose() async {
    _closed = true;
    _heartbeat?.cancel();
    try {
      // Wait for every accepted operation, including failed imports/opens.
      await Future.wait<Object?>(
        [..._operations, ..._opening.values].map(
          (operation) => operation.then<Object?>(
            (_) => null,
            onError: (Object _, StackTrace _) {
              // The original future still reports failure to its consumer.
              // Teardown must continue to close storage and erase plaintext.
              AppFileLogger.log('[media] operation failed during shutdown');
              return null;
            },
          ),
        ),
      );
    } finally {
      for (final timer in _expiry.values) {
        timer.cancel();
      }
      _expiry.clear();
      _pins.clear();
      _unleased.clear();
      _cleanupFailures.clear();
      try {
        if (_temporary != null && await _temporary!.exists()) {
          // Dispose is not permission to erase sole captures or unknown crash
          // stages. Retain the marker for bounded restart recovery of SDK
          // journal entries; only authenticated redundant copies can retire.
          var count = 0;
          await for (final entry in _temporary!.list(followLinks: false)) {
            if (++count > 1024) break;
            if (entry is! File) continue;
            final id = _readableId(entry.path);
            if (id == null) continue;
            try {
              if (await _matchesCanonicalCopy(id, entry)) await entry.delete();
            } catch (_) {
              AppFileLogger.log('[media] shutdown copy preserved');
            }
          }
        }
      } finally {
        await _runtimeLock?.close();
        _runtimeLock = null;
        if (_temporary != null && await _temporary!.exists()) {
          await _removeEmptyRuntime(_temporary!);
        }
        _key = null;
      }
    }
  }
}

class _PreparedMedia {
  const _PreparedMedia(this.id, this.path, this.size, this.digest);
  final String id;
  final String path;
  final int size;
  final String digest;
}

// Capture only bounded, sendable input; never capture a store/DB/Future graph.
Future<String> _decryptWorker(
  String source,
  String? destination,
  String id,
  List<int> key,
  bool nativeCrypto, {
  int? expectedSize,
}) {
  final token = nativeCrypto ? RootIsolateToken.instance : null;
  if (nativeCrypto && token == null) {
    throw StateError('Media platform worker unavailable');
  }
  return Isolate.run(() {
    if (token != null) {
      DartPluginRegistrant.ensureInitialized();
      BackgroundIsolateBinaryMessenger.ensureInitialized(token);
      // Local fork registers availability only, without global crypto override.
      FlutterCryptography.registerWith();
    }
    return EncryptedMediaFormat.decrypt(
      source: source,
      destination: destination,
      objectId: id,
      key: key,
      nativeCrypto: nativeCrypto,
      expectedSize: expectedSize,
    );
  });
}

Future<String> _encryptValidatedWorker(
  String source,
  String destination,
  String id,
  List<int> key,
  bool nativeCrypto,
) {
  final token = nativeCrypto ? RootIsolateToken.instance : null;
  if (nativeCrypto && token == null) {
    throw StateError('Media platform worker unavailable');
  }
  return Isolate.run(() async {
    if (token != null) {
      DartPluginRegistrant.ensureInitialized();
      BackgroundIsolateBinaryMessenger.ensureInitialized(token);
      // Local fork registers availability only, without global crypto override.
      FlutterCryptography.registerWith();
    }
    final expected = await EncryptedMediaFormat.encrypt(
      source: source,
      destination: destination,
      objectId: id,
      key: key,
      nativeCrypto: nativeCrypto,
    );
    final actual = await EncryptedMediaFormat.decrypt(
      source: destination,
      objectId: id,
      key: key,
      nativeCrypto: nativeCrypto,
    );
    if (expected != actual) {
      throw StateError('Encrypted media validation failed');
    }
    return actual;
  });
}

Future<({int size, String digest})> _fingerprintMedia(String path) =>
    Isolate.run(() async {
      final file = File(path);
      return (
        size: await file.length(),
        digest: (await sha256.bind(file.openRead()).first).toString(),
      );
    });

Future<void> _writeMediaStage(String path, List<int> bytes) async {
  final input = TransferableTypedData.fromList([
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
  ]);
  await Isolate.run(() async {
    final data = input.materialize().asUint8List();
    final output = await File(path).open(mode: FileMode.write);
    try {
      const chunk = 256 * 1024;
      for (var offset = 0; offset < data.length; offset += chunk) {
        await output.writeFrom(data, offset, min(offset + chunk, data.length));
      }
      await output.flush();
    } finally {
      await output.close();
    }
  });
}

Future<Uint8List> _readMediaBytesWorker(
  String source,
  String id,
  List<int> key,
  bool nativeCrypto,
  int maxBytes,
  int size,
  String digest,
) async {
  final token = nativeCrypto ? RootIsolateToken.instance : null;
  if (nativeCrypto && token == null) {
    throw StateError('Media platform worker unavailable');
  }
  final result = await Isolate.run(() async {
    if (token != null) {
      DartPluginRegistrant.ensureInitialized();
      BackgroundIsolateBinaryMessenger.ensureInitialized(token);
      FlutterCryptography.registerWith();
    }
    final read = await EncryptedMediaFormat.decryptBytes(
      source: source,
      objectId: id,
      key: key,
      maxBytes: maxBytes,
      expectedSize: size,
      nativeCrypto: nativeCrypto,
    );
    if (read.digest != digest) {
      throw StateError('Media index validation failed');
    }
    return TransferableTypedData.fromList([read.bytes]);
  });
  return result.materialize().asUint8List();
}
