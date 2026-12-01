// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'ios_nse_sqlite_probe.dart';
import 'ios_nse_result_bridge.dart';
export 'ios_nse_result_bridge.dart' show deliverNseProbeResult;

/// Separate compilation root; does not initialize Flutter bindings or a UI.
Future<void> main(List<String> arguments) => peerlinkNseProbe(arguments);

@pragma('vm:entry-point')
Future<void> peerlinkNseProbe(List<String> arguments) async {
  var passed = false;
  var failure = 'none';
  try {
    if (arguments.length != 1 || !Directory(arguments.single).isAbsolute) {
      throw StateError('NSE probe requires a native temporary root');
    }
    // Proves an async turn in the isolate before synchronous SQLite work.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await runNseSqliteProbe(Directory(arguments.single));
    passed = true;
  } catch (error) {
    failure = classifyNseProbeFailure(error);
  }
  if (passed) developer.log('nse_dart_sqlite_pass', name: 'peerlink.nse');
  await deliverNseProbeResult(passed, failure);
}

/// Closed diagnostic vocabulary; exception text never crosses the bridge.
String classifyNseProbeFailure(Object error) {
  if (error is FileSystemException) return 'temp_io';
  if (error is ArgumentError) {
    final message = error.message.toString();
    if (message.contains('No asset with id')) return 'asset_mapping';
    if (message.contains('Failed to load dynamic library')) return 'asset_load';
    return 'native_asset';
  }
  return 'sqlite';
}
