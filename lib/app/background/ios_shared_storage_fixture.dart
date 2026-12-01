// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';
import '../../core/platform/ios_shared_storage_access.dart';
import '../../core/runtime/canonical_database.dart';
import '../../core/runtime/canonical_group_key_store.dart';
import '../../core/runtime/storage_service.dart';
import '../../core/security/identity_service.dart';
import '../composition/shared_storage_composition.dart';

/// Explicit alternate Runner target. It never imports main.dart or opens the
/// production private root/default Keychain service. No secrets enter files.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterCryptography.registerWith();
  var passed = false;
  try {
    if (!const bool.fromEnvironment('NSE_SHARED_STORAGE_FIXTURE')) {
      throw StateError('Shared fixture disabled');
    }
    final access = IosSharedStorageAccess();
    final fixture = await access.acquireFixture();
    try {
      if (!await File(
            '${fixture.source.path}/${CanonicalDatabase.relativePath}',
          ).exists() &&
          !await File(
            '${fixture.lease.root.path}/${CanonicalDatabase.relativePath}',
          ).exists()) {
        final identity = IdentityService(
          keyStore: SecureIdentityKeyStore(secrets: fixture.secrets),
        );
        await identity.initialize();
        final source = StorageService(
          secretStore: fixture.secrets,
          canonicalRootResolver: () async => fixture.source,
        );
        try {
          await source.init();
          await source.getSettings().put(
            'peerlink.shared_fixture.ready.v1',
            true,
          );
          await source.saveMediaBytes(
            peerId: 'shared-fixture',
            messageId: 'media',
            fileName: 'fixture.bin',
            bytes: Uint8List.fromList([1, 2, 3, 4]),
          );
          final key = (await fixture.secrets.read(CanonicalDatabase.keyName))!;
          final history = CanonicalGroupKeyStore(
            '${fixture.source.path}/${CanonicalDatabase.relativePath}',
            key,
          );
          for (final version in [1, 2]) {
            await history.write({
              '${CanonicalGroupKeyStore.keyPrefix}group:shared-fixture':
                  base64Encode(List.filled(32, version)),
              '${CanonicalGroupKeyStore.versionPrefix}group:shared-fixture':
                  version,
            }, null);
          }
        } finally {
          await source.dispose();
        }
      }
    } finally {
      await fixture.lease.release();
    }
    await SharedStorageComposition.relocate(
      access: access,
      privateRoot: fixture.source,
      privateSecrets: fixture.secrets,
      quiesce: () async {},
      checkpoint: (_) async {},
    );
    passed = await SharedStorageComposition.withInbound(
      access: access,
      settingsKeys: ['peerlink.shared_fixture.ready.v1'],
      groupIds: ['group:shared-fixture'],
      run: (scope) async =>
          scope.storage.getSettings().get('peerlink.shared_fixture.ready.v1') ==
          true,
    );
  } catch (_) {
    passed = false;
  }
  runApp(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: Text(
            passed ? 'Shared foundation PASS' : 'Shared foundation unavailable',
          ),
        ),
      ),
    ),
  );
}
