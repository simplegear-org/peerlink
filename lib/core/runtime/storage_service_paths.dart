// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import '../platform/storage_filesystem_protection.dart';

import 'package:path_provider/path_provider.dart';
import 'ios_media_reconciliation.dart';
import 'ios_storage_root_migration.dart';
import 'canonical_database.dart';

class StorageServicePaths {
  const StorageServicePaths._();

  static Future<Directory> resolveRootDirectory({
    bool foreground = true,
  }) async {
    if (Platform.isIOS) {
      // Native Foundation directories remain available when HOME/TMPDIR are
      // absent in an installed release process. Never fall back to iOS tmp.
      final support = await getApplicationSupportDirectory();
      final destination = Directory('${support.path}/peerlink');
      await StorageFilesystemProtection.prepareCanonical(
        destination,
        foreground: foreground,
      );
      if (!foreground ||
          await File(
            '${destination.path}/${CanonicalDatabase.relativePath}',
          ).exists()) {
        return destination;
      }
      final legacyRoots = iosLegacyStorageRoots(support);
      final canonical = await IosStorageRootMigration.resolve(
        destination: destination,
        legacyRoots: legacyRoots,
      );
      final container = support.parent.parent;
      final reconciled = await IosMediaReconciliation.reconcile(
        canonicalRoot: canonical,
        sourceRoots: <Directory>[
          ...legacyRoots,
          Directory('${destination.path}.pre-migration-v1'),
          Directory('${destination.path}.pre-migration-v2'),
        ],
        pickedImagesRoot: Directory(
          '${container.path}/Documents/picked_images',
        ),
      );
      await StorageFilesystemProtection.prepareCanonical(
        reconciled,
        foreground: foreground,
      );
      return reconciled;
    }
    if (Platform.isAndroid) {
      final support = await getApplicationSupportDirectory();
      await StorageFilesystemProtection.prepareCanonical(
        Directory('${support.path}/peerlink'),
        foreground: foreground,
      );
      return resolveAndroidRoot(
        support: support,
        foreground: foreground,
        legacyRoots: [
          Directory('${support.path}/.peerlink'),
          if (Platform.environment['HOME'] case final String home
              when home.isNotEmpty)
            Directory('$home/.peerlink'),
          if (Platform.environment['TMPDIR'] case final String tmp
              when tmp.isNotEmpty)
            Directory('$tmp/peerlink'),
          Directory('${Directory.current.path}/.peerlink'),
          Directory('${Directory.systemTemp.path}/.peerlink'),
          Directory('${Directory.systemTemp.path}/peerlink'),
          Directory('${(await getTemporaryDirectory()).path}/.peerlink'),
          Directory('${(await getTemporaryDirectory()).path}/peerlink'),
        ],
      );
    }
    // Desktop uses its platform persistent support directory too. Resolution
    // failure is explicit; a database must never silently move to tmp/cache.
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      final legacy = Directory(
        Platform.isMacOS
            ? '$home/Library/Application Support/peerlink'
            : '$home/.peerlink',
      );
      if (Platform.isMacOS || await legacy.exists()) {
        await legacy.create(recursive: true);
        return legacy;
      }
    }
    final support = await getApplicationSupportDirectory();
    final root = Directory('${support.path}/peerlink');
    await root.create(recursive: true);
    return root;
  }

  /// Update-only relocation on the same app-private filesystem, without a
  /// plaintext DB copy. Ambiguous roots block rather than select empty history.
  static Future<Directory> resolveAndroidRoot({
    required Directory support,
    required List<Directory> legacyRoots,
    required bool foreground,
  }) async {
    final destination = Directory('${support.path}/peerlink');
    if (!foreground ||
        await File(
          '${destination.path}/${CanonicalDatabase.relativePath}',
        ).exists()) {
      return destination;
    }
    final destinationExists = await destination.exists();
    final sources = <String, Directory>{};
    for (final root in legacyRoots) {
      if (root.path == destination.path || !await root.exists()) continue;
      if (await File('${root.path}/sqlite/peerlink_chat.sqlite').exists() ||
          await Directory('${root.path}/secure_storage').exists()) {
        sources[await root.resolveSymbolicLinks()] = root;
      }
    }
    if (sources.length > 1) {
      throw StateError('Ambiguous Android legacy storage roots');
    }
    if (destinationExists) {
      if (sources.isNotEmpty) {
        throw StateError('Android destination conflicts with legacy storage');
      }
      return destination;
    }
    if (sources.isNotEmpty) {
      // Rename failure propagates. No cache fallback or new empty authority.
      return sources.values.single.rename(destination.path);
    }
    await destination.create(recursive: true);
    return destination;
  }

  static List<Directory> iosLegacyStorageRoots(Directory support) {
    final container = support.parent.parent;
    // path_provider temporary == Library/Caches on Foundation 2.6.0;
    // the historical Dart Directory.systemTemp root is container/tmp.
    return [
      Directory('${container.path}/tmp/.peerlink'),
      Directory('${container.path}/tmp/peerlink'),
      Directory('${container.path}/Library/Caches/.peerlink'),
      Directory('${container.path}/Library/Caches/peerlink'),
      Directory('${container.path}/.peerlink'),
    ];
  }

  static List<Directory> historicalStorageRoots(Directory root) => [
    if (Platform.isIOS ||
        iosContainerForMediaRoot('${root.path}/media') != null)
      ...iosLegacyStorageRoots(root.parent),
    if (Platform.isAndroid) ...[
      Directory('${root.parent.path}/.peerlink'),
      Directory('${Directory.systemTemp.path}/.peerlink'),
      Directory('${Directory.systemTemp.path}/peerlink'),
    ],
    Directory('${root.path}.pre-migration-v1'),
    Directory('${root.path}.pre-migration-v2'),
    Directory('${root.path}.migration-v2'),
  ];

  static List<String> historicalDatabasePaths(Directory root) =>
      historicalStorageRoots(
        root,
      ).map((source) => '${source.path}/sqlite/peerlink_chat.sqlite').toList();

  static String safeMediaFileName(String fileName) {
    return fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  }

  static String? iosContainerForMediaRoot(String? mediaRoot) {
    if (mediaRoot == null) return null;
    for (final suffix in [
      '/Library/Application Support/peerlink/media',
      '/tmp/.peerlink/media',
      '/tmp/peerlink/media',
    ]) {
      if (mediaRoot.endsWith(suffix)) {
        return mediaRoot.substring(0, mediaRoot.length - suffix.length);
      }
    }
    return null;
  }

  static Set<String> legacyMediaCandidateDirectories({
    required String peerId,
    String? previousPath,
    String? currentMediaRoot,
  }) {
    final candidateDirs = <String>{};
    final container = iosContainerForMediaRoot(currentMediaRoot);
    if (container != null) {
      for (final root in [
        'Library/Application Support/peerlink',
        'Library/Application Support/peerlink.pre-migration-v1',
        'Library/Application Support/peerlink.pre-migration-v2',
        'tmp/.peerlink',
        'tmp/peerlink',
        'Library/Caches/.peerlink',
        'Library/Caches/peerlink',
        '.peerlink',
      ]) {
        candidateDirs.add('$container/$root/media/$peerId');
      }
    }
    final prev = previousPath?.trim();
    if (prev != null && prev.isNotEmpty) {
      final prevParent = File(prev).parent.path;
      if (prevParent.isNotEmpty) {
        candidateDirs.add(prevParent);
      }
    }

    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      candidateDirs.add('$home/.peerlink/media/$peerId');
    }

    final tmpDir = Platform.environment['TMPDIR'];
    if (tmpDir != null && tmpDir.isNotEmpty) {
      candidateDirs.add('$tmpDir/peerlink/media/$peerId');
      candidateDirs.add('$tmpDir/.peerlink/media/$peerId');
    }

    final cwd = Directory.current.path;
    candidateDirs.add('$cwd/.peerlink/media/$peerId');
    candidateDirs.add('${Directory.systemTemp.path}/peerlink/media/$peerId');
    candidateDirs.add('${Directory.systemTemp.path}/.peerlink/media/$peerId');
    return candidateDirs;
  }
}
