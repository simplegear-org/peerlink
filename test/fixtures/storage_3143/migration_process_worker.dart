// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';
import 'package:peerlink/core/runtime/canonical_database.dart';
import 'package:peerlink/core/runtime/canonical_group_key_store.dart';

import 'file_fixture_secrets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('isolated migration worker', () async {
    const path = String.fromEnvironment('MIGRATION_FIXTURE_ROOT');
    const checkpoint = String.fromEnvironment('MIGRATION_FIXTURE_CHECKPOINT');
    const sharedPath = String.fromEnvironment('MIGRATION_FIXTURE_SHARED_ROOT');
    if (path.isEmpty || checkpoint.isEmpty) {
      throw StateError('Worker requires an isolated synthetic fixture');
    }
    final root = Directory(path);
    final marker = File('${root.parent.path}/worker-checkpoint');
    void pause() {
      marker.writeAsStringSync('$pid', flush: true);
      // The parent must SIGKILL this process, never a graceful Dart teardown.
      sleep(const Duration(seconds: 30));
      throw StateError('Parent did not terminate the migration worker');
    }

    if (checkpoint == 'database_export') {
      marker.writeAsStringSync('$pid', flush: true);
    }
    final storage = StorageService(
      secretStore: FileFixtureSecrets(
        File('${root.parent.path}/fixture-secrets.json'),
      ),
      rootDirectoryResolver: () async =>
          sharedPath.isEmpty ? root : Directory(sharedPath),
      legacySourceRoot: sharedPath.isEmpty ? null : root,
      legacyHistoricalRoots: sharedPath.isEmpty ? null : [root],
      migrationPhaseObserver: (phase) {
        if (phase == checkpoint) pause();
      },
    );
    await storage.init();
    if (checkpoint == 'group_key_rotation') {
      final secrets = FileFixtureSecrets(
        File('${root.parent.path}/fixture-secrets.json'),
      );
      final store = CanonicalGroupKeyStore(
        '${root.path}/${CanonicalDatabase.relativePath}',
        (await secrets.read(CanonicalDatabase.keyName))!,
      );
      await store.write(
        {
          '${CanonicalGroupKeyStore.keyPrefix}group:fixture': base64Encode(
            List.filled(32, 9),
          ),
          '${CanonicalGroupKeyStore.versionPrefix}group:fixture': 2,
        },
        null,
        beforeCommit: (_) => pause(),
      );
    }
    throw StateError('Worker completed without reaching requested checkpoint');
  });
}
