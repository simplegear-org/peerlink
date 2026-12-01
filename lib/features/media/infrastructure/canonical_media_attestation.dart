// SPDX-License-Identifier: MPL-2.0
part of 'canonical_media_store.dart';

/// Aggregate evidence only. `complete` describes this limited scope, not the
/// physical privacy/release gates or the preservation of every chat payload.
class CanonicalMediaAttestation {
  CanonicalMediaAttestation(this.status, Map<String, int> counts)
    : counts = Map.unmodifiable(counts);
  final String status;
  final Map<String, int> counts;
  Map<String, Object> toJson() => {'status': status, 'counts': counts};
}

/// A one-shot diagnostic on the existing owner, without initialize/dispose,
/// migration, presentation leases, mutation locks, new keys or plaintext output.
extension CanonicalMediaAttestationAccess on CanonicalMediaStore {
  Future<CanonicalMediaAttestation> attest({
    int maxObjects = 1024,
    int maxRows = 8192,
    int maxBytes = 256 * 1024 * 1024,
    Duration timeout = const Duration(seconds: 30),
    Stream<void>? cancellation,
  }) async {
    if (_closed ||
        databasePath != '${root.path}/${CanonicalDatabase.relativePath}') {
      return CanonicalMediaAttestation('unavailable', const {});
    }
    if (maxObjects < 1 ||
        maxObjects > 4096 ||
        maxRows < 1 ||
        maxRows > 65536 ||
        maxBytes < 1 ||
        maxBytes > CanonicalMediaStore.recoveryEvidenceLimit ||
        timeout <= Duration.zero ||
        timeout > const Duration(minutes: 2)) {
      throw ArgumentError('Invalid attestation bounds');
    }
    return _track(
      _attestBounded(maxObjects, maxRows, maxBytes, timeout, cancellation),
    );
  }

  Future<CanonicalMediaAttestation> _attestBounded(
    int maxObjects,
    int maxRows,
    int maxBytes,
    Duration timeout,
    Stream<void>? cancellation,
  ) async {
    final stopped = Completer<CanonicalMediaAttestation>();
    final subscription = cancellation?.listen(
      (_) {
        if (!stopped.isCompleted) {
          stopped.complete(CanonicalMediaAttestation('cancelled', const {}));
        }
      },
      onError: (Object _, StackTrace _) {
        if (!stopped.isCompleted) {
          stopped.complete(CanonicalMediaAttestation('unavailable', const {}));
        }
      },
    );
    final timer = Timer(timeout, () {
      if (!stopped.isCompleted) {
        stopped.complete(CanonicalMediaAttestation('timeout', const {}));
      }
    });
    final port = ReceivePort();
    Isolate? worker;
    try {
      // A pending platform read may finish after cancellation. It cannot create
      // keys or start the worker, and its error is consumed by Future.any.
      final keys = await Future.any<Object>([
        Future.wait([
          secrets.read(CanonicalDatabase.keyName),
          secrets.read(CanonicalMediaStore.keyName),
        ]),
        stopped.future,
      ]);
      if (keys is CanonicalMediaAttestation) return keys;
      final values = keys as List<String?>;
      if (values.any((value) => value == null)) {
        return CanonicalMediaAttestation('unavailable', const {});
      }
      final mediaKey = base64Decode(values[1]!);
      if (mediaKey.length != 32) {
        return CanonicalMediaAttestation('unavailable', const {});
      }
      worker = await Isolate.spawn(
        _attestCanonicalMedia,
        (
          reply: port.sendPort,
          root: root.path,
          databaseKey: values[0]!,
          mediaKey: mediaKey,
          maxObjects: maxObjects,
          maxRows: maxRows,
          maxBytes: maxBytes,
          token: nativeCrypto ? RootIsolateToken.instance : null,
          nativeCrypto: nativeCrypto,
        ),
        onError: port.sendPort,
        onExit: port.sendPort,
      );
      return await Future.any([
        port.first.then(
          (message) => message is CanonicalMediaAttestation
              ? message
              : CanonicalMediaAttestation('unavailable', const {}),
        ),
        stopped.future,
      ]);
    } catch (_) {
      // Native/SQL/platform errors can contain paths, SQL and keys.
      return CanonicalMediaAttestation('unavailable', const {});
    } finally {
      worker?.kill(priority: Isolate.immediate);
      timer.cancel();
      await subscription?.cancel();
      port.close();
    }
  }
}

typedef _AttestationInput = ({
  SendPort reply,
  String root,
  String databaseKey,
  List<int> mediaKey,
  int maxObjects,
  int maxRows,
  int maxBytes,
  RootIsolateToken? token,
  bool nativeCrypto,
});

Future<void> _attestCanonicalMedia(_AttestationInput input) async {
  Database? db;
  late CanonicalMediaAttestation result;
  final counts = <String, int>{};
  var complete = true;
  try {
    if (input.nativeCrypto) {
      if (input.token == null) throw StateError('Platform unavailable');
      DartPluginRegistrant.ensureInitialized();
      BackgroundIsolateBinaryMessenger.ensureInitialized(input.token!);
      FlutterCryptography.registerWith();
    }
    final root = Directory(Directory(input.root).resolveSymbolicLinksSync());
    final file = File('${root.path}/${CanonicalDatabase.relativePath}');
    final before = file.statSync();
    db = CanonicalDatabase.openForAttestation(
      root: root,
      key: input.databaseKey,
      maxBytes: input.maxBytes,
    );
    counts['authenticatedDatabases'] = 1;
    counts['schemaVersion'] =
        db.select('PRAGMA user_version').single.values.first as int;
    counts['migrationComplete'] = db
        .select(
          "SELECT 1 FROM canonical_storage_migration WHERE version=2 AND phase='complete'",
        )
        .length;
    counts['mediaVersionCurrent'] = db
        .select(
          "SELECT 1 FROM media_versions WHERE owner='objects' AND version=4",
        )
        .length;
    if (counts['schemaVersion'] != 4 ||
        counts['migrationComplete'] != 1 ||
        counts['mediaVersionCurrent'] != 1) {
      complete = false;
    }
    final objects = db.select(
      'SELECT substr(id,1,33) id, size, substr(digest,1,65) digest '
      'FROM media_objects LIMIT ?',
      [input.maxObjects + 1],
    );
    if (objects.length > input.maxObjects) complete = false;
    final ids = objects.take(input.maxObjects).map((row) => row['id']).toSet();
    var bytes = 0;
    for (final row in objects.take(input.maxObjects)) {
      final id = row['id'] as String;
      if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ||
          row['size'] is! int ||
          (row['size'] as int) < 0) {
        counts.update('invalidObjects', (n) => n + 1, ifAbsent: () => 1);
        continue;
      }
      final object = File(
        '${root.path}/media/objects/${id.substring(0, 2)}/$id.plm',
      );
      final type = FileSystemEntity.typeSync(object.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        counts.update('missingObjects', (n) => n + 1, ifAbsent: () => 1);
        continue;
      }
      if (type != FileSystemEntityType.file ||
          object.resolveSymbolicLinksSync() != object.absolute.path) {
        counts.update('invalidObjects', (n) => n + 1, ifAbsent: () => 1);
        continue;
      }
      final length = object.lengthSync();
      if (length > input.maxBytes - bytes) {
        complete = false;
        break;
      }
      bytes += length;
      try {
        final digest = await EncryptedMediaFormat.decrypt(
          source: object.path,
          objectId: id,
          key: input.mediaKey,
          nativeCrypto: input.nativeCrypto,
          expectedSize: row['size'] as int,
        );
        if (digest != row['digest']) throw StateError('Index mismatch');
        counts.update('authenticatedObjects', (n) => n + 1, ifAbsent: () => 1);
      } catch (_) {
        counts.update('invalidObjects', (n) => n + 1, ifAbsent: () => 1);
      }
    }
    // Stream bounded reference rows; never select source paths or payloads.
    var remaining = input.maxRows;
    for (final query in [
      "SELECT substr(media_id,1,33) media_id, owner='_migration_recovery' recovery FROM media_references",
      'SELECT substr(media_id,1,33) media_id, 0 recovery FROM avatar_references',
      'SELECT substr(media_id,1,33) media_id, 0 recovery FROM message_attachments WHERE media_id IS NOT NULL',
      'SELECT substr(thumbnail_media_id,1,33) media_id, 0 recovery FROM message_attachments WHERE thumbnail_media_id IS NOT NULL',
      'SELECT substr(source_media_id,1,33) media_id, 0 recovery FROM media_derivations',
      'SELECT substr(media_id,1,33) media_id, 0 recovery FROM media_derivations',
      'SELECT substr(object_id,1,33) media_id, 1 recovery FROM media_legacy_sources WHERE cleaned=0',
    ]) {
      final statement = db.prepare('$query LIMIT ?');
      try {
        final cursor = statement.selectCursor([remaining + 1]);
        while (cursor.moveNext()) {
          if (remaining-- <= 0) {
            complete = false;
            break;
          }
          final row = cursor.current;
          counts.update('checkedReferences', (n) => n + 1, ifAbsent: () => 1);
          if (row['recovery'] == 1) {
            counts.update(
              'pendingRecoveryReferences',
              (n) => n + 1,
              ifAbsent: () => 1,
            );
          }
          if (!ids.contains(row['media_id'])) {
            if (objects.length <= input.maxObjects) {
              counts.update(
                'orphanReferences',
                (n) => n + 1,
                ifAbsent: () => 1,
              );
            } else {
              complete = false;
            }
          }
        }
      } finally {
        statement.close();
      }
      if (remaining <= 0) {
        complete = false;
        break;
      }
    }
    CanonicalDatabase.requireNoAttestationSidecars(file);
    final after = file.statSync();
    if (before.size != after.size || before.modified != after.modified) {
      complete = false;
    }
    result = CanonicalMediaAttestation(
      complete ? 'complete' : 'incomplete',
      counts,
    );
  } catch (_) {
    result = CanonicalMediaAttestation('unavailable', counts);
  } finally {
    db?.close();
  }
  // Completion is published only after normal connection teardown. The parent
  // can retire the worker immediately on receipt without preempting close.
  input.reply.send(result);
}
