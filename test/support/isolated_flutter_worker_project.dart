// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

/// Each process-test suite owns native asset installation/compiler output.
/// Nested Flutter commands must never replace the parent's SQLCipher dylib.
/// Reuses the resolved dependency graph offline and keeps real SQLCipher hooks.
Future<Directory> createIsolatedFlutterWorkerProject() async {
  final created = await Directory.systemTemp.createTemp(
    'peerlink-worker-build-',
  );
  final project = Directory(await created.resolveSymbolicLinks());
  try {
    final source = File('.dart_tool/package_config.json');
    final config =
        jsonDecode(await source.readAsString()) as Map<String, dynamic>;
    final packages = (config['packages'] as List).cast<Map>();
    for (final package in packages) {
      package['rootUri'] = source.absolute.uri
          .resolve(package['rootUri'] as String)
          .toString();
    }
    const name = 'peerlink_process_worker';
    packages.add({
      'name': name,
      'rootUri': project.uri.toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.11',
    });
    final target = File('${project.path}/.dart_tool/package_config.json');
    await target.parent.create(recursive: true);
    await target.writeAsString(jsonEncode(config));
    final graph =
        jsonDecode(await File('.dart_tool/package_graph.json').readAsString())
            as Map<String, dynamic>;
    graph['roots'] = [name];
    (graph['packages'] as List).add({
      'name': name,
      'version': '1.0.0',
      'dependencies': ['flutter', 'peerlink'],
      'devDependencies': ['flutter_test'],
    });
    await File(
      '${project.path}/.dart_tool/package_graph.json',
    ).writeAsString(jsonEncode(graph));
    // Reuse downloaded binaries, not hook/compiler output or live native-asset
    // destinations. The unchanged sqlite3 hook verifies its pinned SHA-256 on
    // every copied cache entry. Workers still own their installation/output;
    // offline process tests must not redownload the same SQLCipher per suite.
    const cachePath = '.dart_tool/hooks_runner/shared/sqlite3/build';
    final cache = Directory(cachePath);
    if (await cache.exists()) {
      await for (final entry in cache.list(followLinks: false)) {
        final name = entry.uri.pathSegments.where((p) => p.isNotEmpty).last;
        if (entry is! Directory ||
            !RegExp(r'^download-[0-9a-f]+$').hasMatch(name)) {
          continue;
        }
        final binary = File('${entry.path}/libsqlcipher.dylib');
        if (!await binary.exists()) continue;
        final target = File(
          '${project.path}/$cachePath/$name/libsqlcipher.dylib',
        );
        await target.parent.create(recursive: true);
        await binary.copy(target.path);
      }
    }
    await File('${project.path}/pubspec.yaml').writeAsString('''
name: $name
environment:
  sdk: ^3.11.0
dependencies:
  flutter:
    sdk: flutter
  peerlink:
    path: ${Directory.current.path}
dev_dependencies:
  flutter_test:
    sdk: flutter
hooks:
  user_defines:
    sqlite3:
      source: sqlcipher
''');
    return project;
  } catch (_) {
    await project.delete(recursive: true);
    rethrow;
  }
}
