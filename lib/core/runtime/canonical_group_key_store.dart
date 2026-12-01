// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../platform/ios_storage_execution_guard.dart';
import '../messaging/inbound_execution.dart';
import '../security/secret_state_box.dart';
import '../security/group_key_delivery.dart';
import 'application_persistence.dart';
import 'canonical_database.dart';
import 'structured_diagnostic.dart';

class CanonicalGroupKeyException extends StateError
    implements DiagnosticFailure {
  CanonicalGroupKeyException(this.diagnosticReason)
    : super('Canonical group key operation failed');
  @override
  final DiagnosticReason diagnosticReason;
}

/// Physical group-key persistence in the existing canonical SQLCipher file.
/// GroupKeyService retains authorization/workflow ownership. Each worker closes
/// its connection; no connection or native key handle crosses an isolate.
class CanonicalGroupKeyStore
    implements HistoricalSecretStateBox, GroupKeyDeliveryStore {
  const CanonicalGroupKeyStore(this.path, this.databaseKey);
  final String path;
  final String databaseKey;
  static const keyPrefix = 'peerlink.group_key.v2.';
  static const versionPrefix = 'peerlink.group_key_version.v2.';

  Future<T> _run<T>(
    T Function(Database) action, {
    bool readOnly = false,
  }) async {
    final file = path;
    final key = databaseKey;
    final guard = await IosStorageExecutionGuard.acquire();
    try {
      guard.check();
      final execution = InboundExecution.current;
      final maximum = Platform.isIOS ? 750 : 5000;
      final remaining = execution?.remaining;
      return await _runWorker(
        file,
        key,
        action,
        readOnly,
        remaining == null
            ? maximum
            : remaining.inMilliseconds.clamp(0, maximum),
        remaining == null ? null : DateTime.now().add(remaining),
      );
    } finally {
      await guard.release();
    }
  }

  static Future<T> _runWorker<T>(
    String file,
    String key,
    T Function(Database) action,
    bool readOnly,
    int busyTimeout,
    DateTime? deadline,
  ) => Isolate.run(() {
    if (deadline != null && !DateTime.now().isBefore(deadline)) {
      throw const InboundStopped(
        InboundRunStatus.deadlineReached,
        reason: DiagnosticReason.backgroundExecutionDeadline,
      );
    }
    final db = sqlite3.open(
      file,
      mode: readOnly ? OpenMode.readOnly : OpenMode.readWrite,
    );
    try {
      db.execute('PRAGMA busy_timeout=$busyTimeout');
      CanonicalDatabase.configure(db, key);
      if (readOnly) {
        db.execute('PRAGMA query_only=ON');
      } else {
        db.execute('PRAGMA foreign_keys=ON');
        db.execute('PRAGMA synchronous=FULL');
      }
      if (deadline != null && !DateTime.now().isBefore(deadline)) {
        throw const InboundStopped(
          InboundRunStatus.deadlineReached,
          reason: DiagnosticReason.backgroundExecutionDeadline,
        );
      }
      return action(db);
    } on InboundStopped {
      rethrow;
    } catch (error) {
      // SQLite exceptions can include bound key material. Fixed diagnostics.
      final reason = error is StateError
          ? switch (error.message) {
              'Group key current changed' =>
                DiagnosticReason.groupKeyCurrentChanged,
              'Group key authority changed' =>
                DiagnosticReason.groupKeyRepairMembershipChanged,
              'Conflicting group key version' =>
                DiagnosticReason.groupKeyVersionConflict,
              'Canonical database schema is busy' =>
                DiagnosticReason.databaseBusy,
              'Canonical database could not be unlocked' =>
                DiagnosticReason.databaseUnavailable,
              _ => DiagnosticReason.storageUnavailable,
            }
          : error is SqliteException &&
                (error.resultCode == 5 || error.resultCode == 6)
          ? DiagnosticReason.databaseBusy
          : DiagnosticReason.storageUnavailable;
      throw CanonicalGroupKeyException(reason);
    } finally {
      db.close();
    }
  });

  Future<void> prepare() => _run(
    (db) => _transaction(db, () {
      db.execute('''CREATE TABLE IF NOT EXISTS group_key_history (
      group_id TEXT NOT NULL CHECK(length(group_id)>0),
      key_version INTEGER NOT NULL CHECK(key_version>0),
      key_material BLOB NOT NULL CHECK(length(key_material)=32),
      created_at_ms INTEGER NOT NULL,
      PRIMARY KEY(group_id,key_version))''');
      db.execute('''CREATE TABLE IF NOT EXISTS group_key_current (
      group_id TEXT PRIMARY KEY NOT NULL,
      key_version INTEGER NOT NULL,
      FOREIGN KEY(group_id,key_version)
        REFERENCES group_key_history(group_id,key_version))''');
      db.execute('''CREATE TABLE IF NOT EXISTS group_key_promotion (
      id INTEGER PRIMARY KEY CHECK(id=1), phase TEXT NOT NULL)''');
      db.execute(
        '''CREATE TABLE IF NOT EXISTS group_key_delivery (
      group_id TEXT NOT NULL, key_version INTEGER NOT NULL, peer TEXT NOT NULL,
      ack INTEGER NOT NULL CHECK(ack IN (0,1)), fingerprint TEXT NOT NULL,
      issuer TEXT NOT NULL, created INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0,
      state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
      last_attempt INTEGER, next_attempt INTEGER NOT NULL DEFAULT 0, confirmed INTEGER,
      PRIMARY KEY(group_id,key_version,peer,ack),
      FOREIGN KEY(group_id,key_version) REFERENCES group_key_history(group_id,key_version))''',
      );
      db.execute(
        '''CREATE INDEX IF NOT EXISTS group_key_delivery_due
      ON group_key_delivery(next_attempt) WHERE revoked=0 AND state!='confirmed' ''',
      );
      db.execute(
        '''CREATE TABLE IF NOT EXISTS group_key_epoch(
      group_id TEXT NOT NULL,key_version INTEGER NOT NULL,issuer TEXT NOT NULL,roster TEXT NOT NULL,
      receiver TEXT,receiver_moderator INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(group_id,key_version),FOREIGN KEY(group_id,key_version) REFERENCES group_key_history)''',
      );
      final epochColumns = db
          .select('PRAGMA table_info(group_key_epoch)')
          .map((row) => row['name'])
          .toSet();
      if (!epochColumns.contains('receiver')) {
        db.execute('ALTER TABLE group_key_epoch ADD COLUMN receiver TEXT');
      }
      if (!epochColumns.contains('receiver_moderator')) {
        db.execute(
          'ALTER TABLE group_key_epoch ADD COLUMN receiver_moderator INTEGER NOT NULL DEFAULT 0',
        );
      }
      db.execute('''CREATE TABLE IF NOT EXISTS group_key_early_ack(
      group_id TEXT NOT NULL,key_version INTEGER NOT NULL,peer TEXT NOT NULL,
      fingerprint TEXT NOT NULL,received INTEGER NOT NULL,
      PRIMARY KEY(group_id,key_version,peer,fingerprint))''');
      // Old queued ACKs had a timer but did not prove a durable transport handoff.
      db.execute(
        "UPDATE group_key_delivery SET state='pending',next_attempt=0 WHERE ack=1 AND revoked=0 AND state='queued'",
      );
      db.execute('''CREATE TABLE IF NOT EXISTS group_key_admission(
      group_id TEXT PRIMARY KEY, roster TEXT NOT NULL, minimum_version INTEGER NOT NULL,
      rotate_by TEXT)''');
      db.execute('''CREATE TABLE IF NOT EXISTS group_key_membership_change(
      group_id TEXT PRIMARY KEY, actor TEXT NOT NULL, before_roster TEXT NOT NULL,
      roster TEXT NOT NULL, adding INTEGER NOT NULL, changed TEXT NOT NULL,
      key_version INTEGER)''');
    }),
  );

  Future<T> _delivery<T>(T Function(Database) action) =>
      ApplicationPersistence.withMutationLock(
        'canonical_storage_v2',
        () => _run(
          (db) => _transaction(db, () {
            _checkDeliveryReady(db);
            return action(db);
          }),
        ),
      );

  // A projection needs one coherent snapshot without the cross-isolate
  // writer lease or BEGIN IMMEDIATE used for delivery mutations.
  Future<T> _deliveryRead<T>(T Function(Database) action) => _run((db) {
    db.execute('BEGIN');
    try {
      _checkDeliveryReady(db);
      return action(db);
    } finally {
      db.execute('ROLLBACK');
    }
  }, readOnly: true);

  static void _checkDeliveryReady(Database db) {
    if (db
            .select('SELECT phase FROM group_key_promotion WHERE id=1')
            .singleOrNull?['phase'] !=
        'complete') {
      throw StateError('Group key promotion requires foreground');
    }
  }

  @override
  Future<void> commitRotation(
    String groupId,
    int? previousVersion,
    String? previousKey,
    int version,
    String key,
    String issuer,
    Set<String> members, {
    bool requirePending = false,
    GroupKeyAuthority? authority,
    bool creating = false,
  }) => _delivery((db) {
    final prior = db
        .select(
          '''SELECT c.key_version,h.key_material FROM group_key_current c
      JOIN group_key_history h USING(group_id,key_version) WHERE group_id=?''',
          [groupId],
        )
        .singleOrNull;
    if (authority != null) {
      final raw = CanonicalApplicationState.readSnapshotPath(
        db,
        'peerlink.group_meta',
        ['state.v1', groupId],
      );
      final absentCreation =
          creating && raw == null && prior == null && authority.owner == issuer;
      final matchingAuthority =
          raw is Map &&
          raw['isGroup'] == true &&
          raw['deletedAtMs'] == null &&
          raw['ownerPeerId'] == authority.owner &&
          (raw['delegationVersion'] ?? 0) == authority.revision &&
          _matchesPeers(raw['memberPeerIds'], members) &&
          _matchesPeers(raw['adminPeerIds'], authority.admins) &&
          (issuer == authority.owner || authority.admins.contains(issuer));
      if (!_matchesPeers(authority.members.toList(), members) ||
          (!absentCreation && !matchingAuthority)) {
        throw StateError('Group key authority changed');
      }
    }
    if (previousVersion != prior?['key_version'] ||
        previousKey !=
            (prior == null
                ? null
                : base64Encode(prior['key_material'] as List<int>))) {
      throw StateError('Group key current changed');
    }
    if (version <= (previousVersion ?? 0) ||
        members.contains('') ||
        !members.contains(issuer) ||
        issuer.isEmpty ||
        db.select(
          'SELECT 1 FROM group_key_history WHERE group_id=? AND key_version>=? LIMIT 1',
          [groupId, version],
        ).isNotEmpty) {
      throw StateError('Conflicting group key version');
    }
    _insert(db, groupId, version, key);
    final roster = _roster(members);
    final fence = db.select(
      'SELECT roster,minimum_version,rotate_by FROM group_key_admission WHERE group_id=?',
      [groupId],
    ).singleOrNull;
    if (requirePending && fence?['rotate_by'] != issuer ||
        fence != null &&
            (roster != fence['roster'] ||
                version < (fence['minimum_version'] as int))) {
      throw StateError('Group key current changed');
    }
    db.execute(
      'INSERT INTO group_key_epoch(group_id,key_version,issuer,roster) VALUES(?,?,?,?)',
      [groupId, version, issuer, roster],
    );
    db.execute(
      'UPDATE group_key_admission SET rotate_by=NULL WHERE group_id=?',
      [groupId],
    );
    if (requirePending) {
      db.execute(
        '''UPDATE group_key_membership_change SET key_version=?
        WHERE group_id=? AND actor=? AND roster=? AND key_version IS NULL''',
        [version, groupId, issuer, roster],
      );
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final fp = groupKeyFingerprint(key);
    _revoke(db, groupId, members);
    for (final member in members) {
      db.execute(
        '''INSERT INTO group_key_delivery
        (group_id,key_version,peer,ack,fingerprint,issuer,created,state,confirmed)
        VALUES(?,?,?,0,?,?,?,?,?)''',
        [
          groupId,
          version,
          member,
          fp,
          issuer,
          now,
          member == issuer ? 'confirmed' : 'pending',
          member == issuer ? now : null,
        ],
      );
    }
    final committed =
        db.select(
              'SELECT key_material FROM group_key_history WHERE group_id=? AND key_version=?',
              [groupId, version],
            ).single['key_material']
            as List<int>;
    if (base64Encode(committed) != key) {
      throw StateError('Conflicting group key version');
    }
    _applyEarlyAcks(db, groupId, version);
  });

  static bool _matchesPeers(Object? raw, Set<String> expected) {
    if (raw == null) return expected.isEmpty;
    if (raw is! List) return false;
    final actual = raw.whereType<String>().toSet();
    return actual.length == expected.length && actual.containsAll(expected);
  }

  static String _roster(Set<String> members) =>
      jsonEncode(members.toList()..sort());

  @override
  Future<void> blockPublication(
    String groupId, {
    Set<String>? previousMembers,
  }) => _delivery((db) {
    if (db.select(
      'SELECT 1 FROM group_key_membership_change WHERE group_id=?',
      [groupId],
    ).isNotEmpty) {
      throw StateError('Group key current changed');
    }
    final existing = db.select(
      'SELECT roster FROM group_key_admission WHERE group_id=?',
      [groupId],
    ).singleOrNull?['roster'];
    if (previousMembers != null &&
        existing != null &&
        existing != '' &&
        existing != _roster(previousMembers)) {
      throw StateError('Group key current changed');
    }
    db.execute(
      """INSERT INTO group_key_admission VALUES(?,'',0,NULL)
      ON CONFLICT(group_id) DO UPDATE SET roster='',rotate_by=NULL""",
      [groupId],
    );
  });

  @override
  Future<List<String>?> epochMembers(
    String groupId,
    int version,
    String issuer,
  ) => _deliveryRead((db) {
    final row = db.select(
      'SELECT roster FROM group_key_epoch WHERE group_id=? AND key_version=? AND issuer=?',
      [groupId, version, issuer],
    ).singleOrNull;
    return row == null
        ? null
        : (jsonDecode(row['roster'] as String) as List).cast<String>();
  });

  @override
  Future<bool> hasEpoch(String groupId, int version) => _deliveryRead(
    (db) => db.select(
      'SELECT 1 FROM group_key_epoch WHERE group_id=? AND key_version=?',
      [groupId, version],
    ).isNotEmpty,
  );

  @override
  Future<void> expectRoster(
    String groupId,
    Set<String> members, {
    String? rotateBy,
    Set<String>? previousMembers,
    int? membershipVersion,
  }) => _delivery(
    (db) => _expectRoster(
      db,
      groupId,
      members,
      rotateBy: rotateBy,
      previousMembers: previousMembers,
      membershipVersion: membershipVersion,
    ),
  );

  static void _expectRoster(
    Database db,
    String groupId,
    Set<String> members, {
    String? rotateBy,
    Set<String>? previousMembers,
    int? membershipVersion,
  }) {
    final roster = _roster(members);
    final admission = db.select(
      'SELECT roster,minimum_version,rotate_by FROM group_key_admission WHERE group_id=?',
      [groupId],
    ).singleOrNull;
    final fence = admission?['roster'];
    if (rotateBy == null &&
        fence != null &&
        fence != roster &&
        (fence == '' ||
            previousMembers != null && fence != _roster(previousMembers))) {
      throw StateError('Group key current changed');
    }
    final current = db
        .select(
          '''SELECT c.key_version,e.roster FROM group_key_current c
      LEFT JOIN group_key_epoch e USING(group_id,key_version) WHERE group_id=?''',
          [groupId],
        )
        .singleOrNull;
    final version = current?['key_version'] as int? ?? 0;
    final previousMinimum = admission?['minimum_version'] as int? ?? 0;
    if (membershipVersion != null &&
        (membershipVersion < previousMinimum ||
            membershipVersion <= version &&
                current?['roster'] != null &&
                current?['roster'] != roster)) {
      throw StateError('Group key current changed');
    }
    final byCurrent = current?['roster'] == roster ? version : version + 1;
    final minimum = membershipVersion != null && membershipVersion > byCurrent
        ? membershipVersion
        : byCurrent;
    db.execute(
      '''INSERT INTO group_key_admission VALUES(?,?,?,?) ON CONFLICT(group_id)
      DO UPDATE SET roster=excluded.roster,minimum_version=max(minimum_version,excluded.minimum_version),
        rotate_by=CASE WHEN roster=excluded.roster THEN coalesce(excluded.rotate_by,rotate_by) ELSE excluded.rotate_by END
      WHERE roster!=excluded.roster OR excluded.rotate_by IS NOT NULL
        OR excluded.minimum_version>minimum_version''',
      [groupId, roster, minimum, rotateBy],
    );
    db.execute(
      'DELETE FROM group_key_membership_change WHERE group_id=? AND roster!=?',
      [groupId, roster],
    );
    _revoke(db, groupId, members);
    if (previousMembers != null) {
      for (final peer in previousMembers.difference(members)) {
        db.execute(
          'DELETE FROM group_key_early_ack WHERE group_id=? AND peer=?',
          [groupId, peer],
        );
      }
    }
    _importCurrentGrants(db, groupId, roster);
  }

  @override
  Future<void> recordConfirmedMembership(ConfirmedGroupMembership change) =>
      _delivery((db) {
        if (db.select(
          "SELECT 1 FROM group_key_admission WHERE group_id=? AND roster=''",
          [change.groupId],
        ).isEmpty) {
          throw StateError('Group key current changed');
        }
        final expected = {...change.before};
        if (change.adding) {
          expected.addAll(change.changed);
        } else {
          expected.removeAll(change.changed);
        }
        if (change.changed.isEmpty ||
            !expected.contains(change.actor) ||
            _roster(expected) != _roster(change.members)) {
          throw StateError('Group key current changed');
        }
        _expectRoster(
          db,
          change.groupId,
          change.members,
          rotateBy: change.actor,
          previousMembers: change.before,
        );
        db.execute(
          '''INSERT INTO group_key_membership_change
      (group_id,actor,before_roster,roster,adding,changed) VALUES(?,?,?,?,?,?)''',
          [
            change.groupId,
            change.actor,
            _roster(change.before),
            _roster(change.members),
            change.adding ? 1 : 0,
            jsonEncode(change.changed),
          ],
        );
      });

  @override
  Future<List<ConfirmedGroupMembership>> pendingMemberships(String actor) =>
      _delivery(
        (db) => db
            .select(
              '''SELECT m.* FROM group_key_membership_change m
          JOIN group_key_admission a USING(group_id) WHERE actor=? AND a.roster=m.roster
          ORDER BY m.rowid LIMIT 16''',
              [actor],
            )
            .map(
              (row) => (
                groupId: row['group_id'] as String,
                actor: row['actor'] as String,
                before: (jsonDecode(row['before_roster'] as String) as List)
                    .cast<String>()
                    .toSet(),
                members: (jsonDecode(row['roster'] as String) as List)
                    .cast<String>()
                    .toSet(),
                adding: row['adding'] == 1,
                changed: (jsonDecode(row['changed'] as String) as List)
                    .cast<String>(),
                version: row['key_version'] as int?,
              ),
            )
            .toList(),
      );

  @override
  Future<void> finishMembership(
    ConfirmedGroupMembership change,
    int version,
  ) => _delivery((db) {
    db.execute(
      '''DELETE FROM group_key_membership_change WHERE group_id=? AND actor=?
      AND roster=? AND key_version=?''',
      [change.groupId, change.actor, _roster(change.members), version],
    );
  });

  @override
  Future<bool> admits(
    String groupId,
    int? version,
    Set<String> members,
  ) => _delivery((db) {
    final row = db
        .select(
          '''SELECT c.key_version,e.roster AS epoch,a.roster AS needed,a.minimum_version FROM group_key_current c
      LEFT JOIN group_key_epoch e USING(group_id,key_version) LEFT JOIN group_key_admission a USING(group_id)
      WHERE c.group_id=?''',
          [groupId],
        )
        .singleOrNull;
    if (row == null) return false;
    final roster = _roster(members);
    return (version == row['key_version'] ||
            version == null && row['needed'] == null && row['epoch'] == null) &&
        (row['epoch'] == null || roster == row['epoch']) &&
        (row['needed'] == null ||
            roster == row['needed'] &&
                roster == row['epoch'] &&
                (row['key_version'] as int) >= (row['minimum_version'] as int));
  });

  static void _revoke(Database db, String groupId, Set<String> members) {
    for (final row in db.select(
      'SELECT DISTINCT peer FROM group_key_delivery WHERE group_id=? AND revoked=0',
      [groupId],
    )) {
      if (!members.contains(row['peer'])) {
        db.execute(
          'UPDATE group_key_delivery SET revoked=1 WHERE group_id=? AND peer=?',
          [groupId, row['peer']],
        );
      }
    }
  }

  @override
  Future<void> revoke(String groupId, Set<String> members) =>
      _delivery((db) => _revoke(db, groupId, members));

  @override
  Future<String?> authorizedKey(
    String groupId,
    int version,
    String recipient,
  ) => _deliveryRead((db) {
    final row = db
        .select(
          '''SELECT key_material,fingerprint FROM group_key_delivery
      JOIN group_key_history USING(group_id,key_version)
      LEFT JOIN group_key_admission USING(group_id)
      WHERE group_id=? AND key_version=? AND peer=? AND ack=0 AND revoked=0
      AND (roster IS NULL OR roster!='')''',
          [groupId, version, recipient],
        )
        .singleOrNull;
    if (row == null) return null;
    final key = base64Encode(row['key_material'] as List<int>);
    if (groupKeyFingerprint(key) != row['fingerprint']) {
      throw StateError('Conflicting group key version');
    }
    return key;
  });

  @override
  Future<void> verifyAndOweAck(
    KeyDelivery item,
    String encoded, {
    List<String>? issuedMembers,
    String? localPeer,
    bool localModerator = false,
    Set<String>? observedMembers,
    Set<String> otherModerators = const {},
  }) => _delivery((db) {
    final row = db.select(
      'SELECT key_material FROM group_key_history WHERE group_id=? AND key_version=?',
      [item.groupId, item.version],
    ).singleOrNull;
    if (!item.ack ||
        row == null ||
        base64Encode(row['key_material'] as List<int>) != encoded ||
        groupKeyFingerprint(encoded) != item.fingerprint) {
      throw StateError('Conflicting group key version');
    }
    if (issuedMembers != null) {
      final members = issuedMembers.toSet();
      if (!members.contains(localPeer) ||
          !members.contains(item.peer) ||
          members.contains('') ||
          members.length != issuedMembers.length) {
        throw StateError('Invalid epoch roster');
      }
      final roster = _roster(members);
      db.execute(
        '''INSERT INTO group_key_epoch(group_id,key_version,issuer,roster,receiver,receiver_moderator)
        VALUES(?,?,?,?,?,?) ON CONFLICT(group_id,key_version) DO UPDATE SET
        receiver=coalesce(receiver,excluded.receiver),
        receiver_moderator=max(receiver_moderator,excluded.receiver_moderator)
        WHERE issuer=excluded.issuer AND roster=excluded.roster''',
        [
          item.groupId,
          item.version,
          item.peer,
          roster,
          localPeer,
          localModerator ? 1 : 0,
        ],
      );
      final epoch = db.select(
        'SELECT issuer,roster FROM group_key_epoch WHERE group_id=? AND key_version=?',
        [item.groupId, item.version],
      ).single;
      if (epoch['issuer'] != item.peer || epoch['roster'] != roster) {
        throw StateError('Conflicting group key version');
      }
      if (observedMembers != null && _roster(observedMembers) == roster) {
        _importCurrentGrants(db, item.groupId, roster);
      }
    }
    final trustedRoster =
        db.select(
              'SELECT roster FROM group_key_epoch WHERE group_id=? AND key_version=?',
              [item.groupId, item.version],
            ).singleOrNull?['roster']
            as String?;
    final epochMembers = trustedRoster == null
        ? const <String>{}
        : (jsonDecode(trustedRoster) as List).cast<String>().toSet();
    final targets = {
      item.peer,
      if (epochMembers.contains(localPeer) && observedMembers != null)
        ...otherModerators
            .intersection(epochMembers)
            .intersection(observedMembers),
    }..remove(localPeer);
    _oweAcks(db, item, targets);
  });

  @override
  Future<void> oweCurrentAcks(
    String groupId,
    String localPeer,
    Set<String> members,
    Set<String> moderators,
  ) => _delivery((db) {
    final epoch = db
        .select(
          '''SELECT c.key_version,e.issuer,h.key_material
      FROM group_key_current c JOIN group_key_epoch e USING(group_id,key_version)
      JOIN group_key_history h USING(group_id,key_version)
      LEFT JOIN group_key_admission a USING(group_id)
      WHERE c.group_id=? AND (e.receiver=? OR e.issuer=?) AND e.roster=?
      AND (a.roster IS NULL OR (a.roster=e.roster AND c.key_version>=a.minimum_version))''',
          [groupId, localPeer, localPeer, _roster(members)],
        )
        .singleOrNull;
    if (epoch == null || !members.contains(localPeer)) return;
    final key = base64Encode(epoch['key_material'] as List<int>);
    _oweAcks(db, (
      groupId: groupId,
      version: epoch['key_version'] as int,
      peer: epoch['issuer'] as String,
      fingerprint: groupKeyFingerprint(key),
      ack: true,
    ), moderators.intersection(members)..remove(localPeer));
  });

  static void _oweAcks(Database db, KeyDelivery item, Set<String> targets) {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final target in targets) {
      db.execute(
        '''INSERT INTO group_key_delivery
      (group_id,key_version,peer,ack,fingerprint,issuer,created,state)
      VALUES(?,?,?,1,?,?,?,'pending')
      ON CONFLICT(group_id,key_version,peer,ack) DO UPDATE SET state='pending',
        next_attempt=CASE WHEN state='confirmed' THEN 0 ELSE next_attempt END
      WHERE group_key_delivery.revoked=0 AND
        group_key_delivery.state IN ('confirmed','awaitingReplay')''',
        [item.groupId, item.version, target, item.fingerprint, item.peer, now],
      );
    }
  }

  static void _importCurrentGrants(Database db, String groupId, String roster) {
    final epoch = db
        .select(
          '''SELECT c.key_version,e.issuer,e.receiver,e.receiver_moderator,h.key_material
      FROM group_key_current c JOIN group_key_epoch e USING(group_id,key_version)
      JOIN group_key_history h USING(group_id,key_version)
      LEFT JOIN group_key_admission a USING(group_id)
      WHERE c.group_id=? AND e.roster=? AND e.receiver IS NOT NULL
      AND (a.roster IS NULL OR (a.roster=e.roster AND c.key_version>=a.minimum_version))''',
          [groupId, roster],
        )
        .singleOrNull;
    if (epoch == null) return;
    final version = epoch['key_version'] as int;
    final fingerprint = groupKeyFingerprint(
      base64Encode(epoch['key_material'] as List<int>),
    );
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final member in (jsonDecode(roster) as List).cast<String>()) {
      final confirmed =
          member == epoch['issuer'] || member == epoch['receiver'];
      final followup = !confirmed && epoch['receiver_moderator'] == 1;
      db.execute(
        '''INSERT OR IGNORE INTO group_key_delivery
        (group_id,key_version,peer,ack,fingerprint,issuer,created,state,confirmed,next_attempt)
        VALUES(?,?,?,0,?,?,?,?,?,?)''',
        [
          groupId,
          version,
          member,
          fingerprint,
          epoch['issuer'],
          now,
          confirmed
              ? 'confirmed'
              : followup
              ? 'followup'
              : 'delegated',
          confirmed ? now : null,
          followup ? now + const Duration(minutes: 30).inMilliseconds : 0,
        ],
      );
    }
    _applyEarlyAcks(db, groupId, version);
  }

  static const _earlyAckRetentionMs = 30 * Duration.millisecondsPerDay;

  static void _applyEarlyAcks(Database db, String groupId, int version) {
    final now = DateTime.now().millisecondsSinceEpoch;
    db.execute(
      '''UPDATE group_key_delivery AS d SET state='confirmed',confirmed=(
      SELECT received FROM group_key_early_ack e
      WHERE e.group_id=d.group_id AND e.key_version=d.key_version AND e.peer=d.peer
      AND e.fingerprint=d.fingerprint AND e.received>=?)
      WHERE d.group_id=? AND d.key_version=? AND d.ack=0 AND d.revoked=0
      AND d.confirmed IS NULL AND EXISTS(SELECT 1 FROM group_key_early_ack e
      WHERE e.group_id=d.group_id AND e.key_version=d.key_version AND e.peer=d.peer
      AND e.fingerprint=d.fingerprint AND e.received>=?)''',
      [
        now - _earlyAckRetentionMs,
        groupId,
        version,
        now - _earlyAckRetentionMs,
      ],
    );
    db.execute(
      'DELETE FROM group_key_early_ack WHERE group_id=? AND key_version=?',
      [groupId, version],
    );
  }

  @override
  Future<KeyAckResult> recordAck(
    KeyDelivery item, {
    required bool activeMember,
  }) => _delivery((db) {
    if (item.ack) return KeyAckResult.rejected;
    final row = db
        .select(
          '''SELECT fingerprint,revoked,confirmed FROM group_key_delivery
      WHERE group_id=? AND key_version=? AND peer=? AND ack=0''',
          [item.groupId, item.version, item.peer],
        )
        .singleOrNull;
    if (row != null) {
      if (!activeMember ||
          row['revoked'] != 0 ||
          row['fingerprint'] != item.fingerprint) {
        return KeyAckResult.rejected;
      }
      if (row['confirmed'] == null) _confirm(db, item);
      return KeyAckResult.confirmed;
    }
    final roster =
        db.select(
              'SELECT roster FROM group_key_epoch WHERE group_id=? AND key_version=?',
              [item.groupId, item.version],
            ).singleOrNull?['roster']
            as String?;
    if (roster != null && !(jsonDecode(roster) as List).contains(item.peer)) {
      return KeyAckResult.rejected;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    db.execute('DELETE FROM group_key_early_ack WHERE received<?', [
      now - _earlyAckRetentionMs,
    ]);
    db.execute(
      '''INSERT OR IGNORE INTO group_key_early_ack
      SELECT ?,?,?,?,? WHERE (SELECT count(*) FROM group_key_early_ack)<4096
      AND (SELECT count(*) FROM group_key_early_ack WHERE group_id=? AND peer=?)<64''',
      [
        item.groupId,
        item.version,
        item.peer,
        item.fingerprint,
        now,
        item.groupId,
        item.peer,
      ],
    );
    return db
            .select(
              '''SELECT 1 FROM group_key_early_ack WHERE
      group_id=? AND key_version=? AND peer=? AND fingerprint=?''',
              [item.groupId, item.version, item.peer, item.fingerprint],
            )
            .isEmpty
        ? KeyAckResult.rejected
        : KeyAckResult.deferred;
  });

  @override
  Future<bool> owesAck(KeyDelivery item) => _deliveryRead((db) {
    if (!item.ack ||
        db
            .select(
              'SELECT 1 FROM group_key_delivery WHERE $_match',
              _args(item),
            )
            .isEmpty) {
      return false;
    }
    final roster =
        db.select('SELECT roster FROM group_key_admission WHERE group_id=?', [
              item.groupId,
            ]).singleOrNull?['roster']
            as String?;
    return roster == null ||
        roster.isNotEmpty && (jsonDecode(roster) as List).contains(item.peer);
  });

  static const _match =
      'group_id=? AND key_version=? AND peer=? AND ack=? AND fingerprint=? AND revoked=0';
  static List<Object> _args(KeyDelivery i) => [
    i.groupId,
    i.version,
    i.peer,
    i.ack ? 1 : 0,
    i.fingerprint,
  ];

  @override
  Future<bool> confirm(KeyDelivery item) =>
      _delivery((db) => _confirm(db, item));

  static bool _confirm(Database db, KeyDelivery item) {
    if (item.ack) return false;
    db.execute(
      "UPDATE group_key_delivery SET state='confirmed',confirmed=? WHERE $_match AND confirmed IS NULL",
      [DateTime.now().millisecondsSinceEpoch, ..._args(item)],
    );
    return db.updatedRows == 1;
  }

  @override
  Future<List<KeyDelivery>> due(
    int now, {
    int limit = 64,
    bool acksOnly = false,
  }) => _deliveryRead(
    (db) => db
        .select(
          '''SELECT * FROM group_key_delivery AS d
    WHERE $_scheduledDelivery AND next_attempt<=? AND (?=0 OR d.ack=1)
    ORDER BY d.ack DESC,next_attempt,created LIMIT ?''',
          [now, acksOnly ? 1 : 0, limit.clamp(1, 64)],
        )
        .map(
          (r) => (
            groupId: r['group_id'] as String,
            version: r['key_version'] as int,
            peer: r['peer'] as String,
            fingerprint: r['fingerprint'] as String,
            ack: r['ack'] == 1,
          ),
        )
        .toList(),
  );

  @override
  Future<int?> nextAttempt() => _deliveryRead(
    (db) =>
        db
                .select(
                  'SELECT min(next_attempt) AS due FROM group_key_delivery AS d WHERE $_scheduledDelivery',
                )
                .single['due']
            as int?,
  );

  static const _scheduledDelivery = """revoked=0
    AND state IN ('pending','queued','retryRequired','followup')
    AND (ack=1 OR EXISTS(SELECT 1 FROM group_key_current c
      WHERE c.group_id=d.group_id AND c.key_version=d.key_version))""";

  @override
  Future<int?> claim(
    KeyDelivery item,
    int now, {
    bool requested = false,
  }) => _delivery((db) {
    final row = db
        .select(
          'SELECT attempts,next_attempt,last_attempt,state FROM group_key_delivery WHERE $_match',
          _args(item),
        )
        .singleOrNull;
    if (row == null) return null;
    final state = row['state'];
    final eligibleRequest =
        requested &&
        !item.ack &&
        (row['last_attempt'] == null ||
            now - (row['last_attempt'] as int) >=
                const Duration(minutes: 1).inMilliseconds);
    if ((!requested &&
            (state == 'confirmed' ||
                state == 'awaitingReplay' ||
                state == 'delegated' ||
                state == 'awaitingDelegatedAck')) ||
        !eligibleRequest && (row['next_attempt'] as int) > now) {
      return null;
    }
    final attempt = (row['attempts'] as int) + 1;
    final delay = Duration(
      minutes: 1 << (attempt - 1).clamp(0, 10),
    ).inMilliseconds;
    db.execute(
      """UPDATE group_key_delivery SET attempts=?,last_attempt=?,next_attempt=?,
      state=CASE WHEN state IN ('delegated','awaitingDelegatedAck') THEN 'followup' ELSE state END WHERE $_match""",
      [attempt, now, now + delay, ..._args(item)],
    );
    return attempt;
  });

  @override
  Future<void> finish(KeyDelivery item, int claim, {required bool queued}) =>
      _delivery((db) {
        db.execute(
          """UPDATE group_key_delivery SET state=CASE
        WHEN state='followup' THEN CASE WHEN ?=1 THEN 'awaitingDelegatedAck' ELSE state END
        ELSE ? END, next_attempt=CASE WHEN ?=1 AND ack=0 AND state!='followup'
          THEN max(next_attempt,last_attempt+?) ELSE next_attempt END
        WHERE $_match AND attempts=? AND state!='confirmed'""",
          [
            queued ? 1 : 0,
            queued ? (item.ack ? 'awaitingReplay' : 'queued') : 'retryRequired',
            queued ? 1 : 0,
            Duration.millisecondsPerDay,
            ..._args(item),
            claim,
          ],
        );
      });

  @override
  Future<KeyDeliveryProgress> progress(
    String groupId,
    Set<String> members,
  ) => _deliveryRead((db) {
    final version =
        db.select(
              'SELECT key_version FROM group_key_current WHERE group_id=?',
              [groupId],
            ).singleOrNull?['key_version']
            as int? ??
        0;
    final rows = db.select(
      'SELECT peer,confirmed FROM group_key_delivery WHERE group_id=? AND key_version=? AND ack=0 AND revoked=0',
      [groupId, version],
    );
    final known = rows.where((r) => members.contains(r['peer'])).toList();
    final roster = db.select(
      'SELECT roster FROM group_key_epoch WHERE group_id=? AND key_version=?',
      [groupId, version],
    ).singleOrNull?['roster'];
    return (
      version: version,
      members: members.length,
      confirmed:
          roster == _roster(members) &&
              known.length == members.length &&
              known.isNotEmpty
          ? known.where((r) => r['confirmed'] != null).length
          : null,
    );
  });

  Future<void> requireComplete() => _run((db) {
    if (db
            .select('SELECT phase FROM group_key_promotion WHERE id=1')
            .singleOrNull?['phase'] !=
        'complete') {
      throw StateError('Group key promotion requires foreground');
    }
  });

  Future<bool> isComplete() => _run(
    (db) =>
        db
            .select('SELECT phase FROM group_key_promotion WHERE id=1')
            .singleOrNull?['phase'] ==
        'complete',
  );

  Future<void> checkpoint(String phase) => _run((db) {
    db.execute('INSERT OR REPLACE INTO group_key_promotion VALUES(1,?)', [
      phase,
    ]);
  });

  static Uint8List validate(String id, int version, Object? encoded) {
    if (id.isEmpty ||
        id.length > 1024 ||
        version <= 0 ||
        encoded is! String ||
        encoded.length != 44) {
      throw StateError('Invalid group key record');
    }
    try {
      final bytes = base64Decode(encoded);
      if (bytes.length == 32) return bytes;
    } on FormatException {
      // Fixed error below, without parser excerpts.
    }
    throw StateError('Invalid group key record');
  }

  static void _insert(Database db, String id, int version, String encoded) {
    final bytes = validate(id, version, encoded);
    db.execute(
      '''INSERT OR IGNORE INTO group_key_history
      VALUES(?,?,?,?)''',
      [id, version, bytes, DateTime.now().millisecondsSinceEpoch],
    );
    final stored = db
        .select(
          '''SELECT key_material FROM group_key_history
      WHERE group_id=? AND key_version=?''',
          [id, version],
        )
        .single;
    if (base64Encode(stored['key_material'] as List<int>) != encoded) {
      throw StateError('Conflicting group key version');
    }
    db.execute(
      '''INSERT INTO group_key_current VALUES(?,?)
      ON CONFLICT(group_id) DO UPDATE SET key_version=excluded.key_version
      WHERE excluded.key_version>group_key_current.key_version''',
      [id, version],
    );
  }

  static T _transaction<T>(Database db, T Function() action) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final result = action();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Validates every pair before source deletion; all sources share one commit.
  Future<void> importRecords(Map<String, Map<int, String>> records) => _run(
    (db) => _transaction(db, () {
      for (final group in records.entries) {
        for (final entry in group.value.entries) {
          _insert(db, group.key, entry.key, entry.value);
        }
      }
      db.execute(
        "INSERT OR REPLACE INTO group_key_promotion VALUES(1,'imported')",
      );
    }),
  );

  Future<Map<String, dynamic>> snapshot({List<String>? groupIds}) => _run((db) {
    final result = <String, dynamic>{};
    const query = '''SELECT c.group_id,c.key_version,h.key_material
      FROM group_key_current c JOIN group_key_history h
      ON h.group_id=c.group_id AND h.key_version=c.key_version''';
    final rows = groupIds == null
        ? db.select(query)
        : [
            for (final id in groupIds)
              ...db.select('$query WHERE c.group_id=?', [id]),
          ];
    for (final row in rows) {
      final id = row['group_id'] as String;
      result['$keyPrefix$id'] = base64Encode(row['key_material'] as List<int>);
      result['$versionPrefix$id'] = row['key_version'];
    }
    return result;
  });

  /// Compare current pair and append immutable history in one writer transaction.
  Future<void> write(
    Map<String, dynamic> values,
    Map<String, dynamic>? expected, {
    @visibleForTesting void Function(Database)? beforeCommit,
  }) => _run(
    (db) => _transaction(db, () {
      final groups = <String>{};
      for (final key in values.keys) {
        if (key.startsWith(keyPrefix)) {
          groups.add(key.substring(keyPrefix.length));
        } else if (key.startsWith(versionPrefix)) {
          groups.add(key.substring(versionPrefix.length));
        } else {
          throw StateError('Unsupported group key mutation');
        }
      }
      for (final id in groups) {
        final row = db
            .select(
              '''SELECT c.key_version,h.key_material
            FROM group_key_current c JOIN group_key_history h
            ON h.group_id=c.group_id AND h.key_version=c.key_version
            WHERE c.group_id=?''',
              [id],
            )
            .singleOrNull;
        if (expected != null &&
            (expected['$versionPrefix$id'] != row?['key_version'] ||
                expected['$keyPrefix$id'] !=
                    (row == null
                        ? null
                        : base64Encode(row['key_material'] as List<int>)))) {
          throw StateError('Group key current changed');
        }
        final version = values['$versionPrefix$id'];
        final key = values['$keyPrefix$id'];
        if (version is! int || key is! String) {
          throw StateError('Incomplete group key pair');
        }
        _insert(db, id, version, key);
      }
      beforeCommit?.call(db);
    }),
  );

  /// Forget outgoing authority, retain history for saved/delayed attachments.
  Future<void> forgetCurrent(String? groupId) => _run((db) {
    if (groupId == null) {
      db.execute('DELETE FROM group_key_current');
    } else {
      db.execute('DELETE FROM group_key_current WHERE group_id=?', [groupId]);
    }
  });

  @override
  Future<({String keyBase64, int version})?> readCurrent(String groupId) =>
      _run((db) {
        final row = db
            .select(
              '''SELECT c.key_version,h.key_material
          FROM group_key_current c JOIN group_key_history h
          ON h.group_id=c.group_id AND h.key_version=c.key_version
          WHERE c.group_id=?''',
              [groupId],
            )
            .singleOrNull;
        return row == null
            ? null
            : (
                keyBase64: base64Encode(row['key_material'] as List<int>),
                version: row['key_version'] as int,
              );
      });

  @override
  Future<String?> readVersion(String groupId, int version) => _run((db) {
    final row = db
        .select(
          '''SELECT key_material FROM group_key_history
      WHERE group_id=? AND key_version=?''',
          [groupId, version],
        )
        .singleOrNull;
    return row == null ? null : base64Encode(row['key_material'] as List<int>);
  });

  @override
  Future<List<String>> readCandidates(String groupId, {int limit = 8}) {
    if (limit < 1 || limit > 8) throw ArgumentError('Invalid history bound');
    return _run(
      (db) => db
          .select(
            '''SELECT key_material FROM group_key_history
      WHERE group_id=? ORDER BY key_version DESC LIMIT ?''',
            [groupId, limit],
          )
          .map((row) => base64Encode(row['key_material'] as List<int>))
          .toList(),
    );
  }
}
