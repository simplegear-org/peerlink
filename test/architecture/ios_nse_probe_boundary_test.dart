// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// An allowlist closes both direct and transitive PeerLink composition escapes.
const _probeFiles = {
  'lib/app/background/ios_nse_probe.dart',
  'lib/app/background/ios_nse_sqlite_probe.dart',
  'lib/app/background/ios_nse_result_bridge.dart',
};
const _allowedPackages = {
  'package:flutter/services.dart',
  'package:sqlite3/sqlite3.dart',
};
const _allowedSdk = {'dart:async', 'dart:developer', 'dart:io', 'dart:ui'};

List<String> _violations(String path, String source) {
  final forbidden = <String>[];
  final directives = RegExp(
    r'^\s*(?:import|export|part)\s+[^;]+;',
    multiLine: true,
  );
  final strings = RegExp("['\"]([^'\"]+)['\"]");
  for (final directive in directives.allMatches(source)) {
    for (final match in strings.allMatches(directive.group(0)!)) {
      final uri = match.group(1)!;
      if (_allowedSdk.contains(uri) || _allowedPackages.contains(uri)) continue;
      if (uri.startsWith('dart:') ||
          (uri.startsWith('package:') &&
              !uri.startsWith('package:peerlink/'))) {
        forbidden.add(uri);
        continue;
      }
      final resolved = uri.startsWith('package:peerlink/')
          ? 'lib/${uri.substring('package:peerlink/'.length)}'
          : File.fromUri(File(path).uri.resolve(uri)).path;
      if (!_probeFiles.contains(resolved)) forbidden.add(uri);
    }
  }
  return forbidden;
}

void main() {
  test('NSE compilation root has only the isolated SQLite probe closure', () {
    for (final path in _probeFiles) {
      expect(
        _violations(path, File(path).readAsStringSync()),
        isEmpty,
        reason: path,
      );
    }
  });

  test(
    'guard rejects main, UI, runtime, calls and conditional import bypasses',
    () {
      for (final uri in [
        'package:peerlink/main.dart',
        'package:peerlink/ui/ui_app.dart',
        'package:peerlink/app/composition/app_composition_root.dart',
        'package:peerlink/core/runtime/network_dependencies.dart',
        'package:peerlink/core/calls/call_service.dart',
        'package:flutter_webrtc/flutter_webrtc.dart',
        'package:peerlink/core/signaling/bootstrap_signaling_service.dart',
        'package:peerlink/core/turn/turn_allocator.dart',
        'package:firebase_core/firebase_core.dart',
        'package:peerlink/app/background/headless_message_runtime.dart',
        'package:peerlink/core/presence/presence_service.dart',
        '../../main.dart',
      ]) {
        expect(_violations(_probeFiles.first, "import '$uri';"), isNotEmpty);
        expect(_violations(_probeFiles.first, "export '$uri';"), isNotEmpty);
        expect(
          _violations(
            _probeFiles.first,
            "import 'dart:io' if (dart.library.io) '$uri';",
          ),
          isNotEmpty,
        );
      }
    },
  );

  test('native/build paths cannot fall back to the foreground bundle', () {
    final script = File('tool/build_ios_nse_probe.sh').readAsStringSync();
    expect(
      script,
      contains('NSE_TARGET=lib/app/background/ios_nse_probe.dart'),
    );
    expect(script, contains('/extension_safe/Flutter.xcframework/'));
    final native = File(
      'ios/PeerLinkNotificationService/FlutterNotificationProbeRuntime.swift',
    ).readAsStringSync();
    expect(native, contains('FlutterDartProject(precompiledDartBundle: app)'));
    for (final source in [script, native]) {
      expect(source, isNot(contains('GeneratedPluginRegistrant')));
      expect(source, isNot(contains('Runner.app')));
      expect(source, isNot(contains('lib/main.dart')));
    }
  });
}
