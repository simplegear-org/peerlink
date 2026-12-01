// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/foundation.dart';

import 'app_file_logger.dart';

/// Debug/profile timing for work started by the foreground isolate.
///
/// Release builds intentionally do not collect this diagnostic. Callers must
/// provide only a stable operation name; arguments and application data are
/// never logged.
class MainIsolateStallDiagnostics {
  MainIsolateStallDiagnostics._();

  static Future<T> measure<T>(
    String operation,
    Future<T> Function() action,
  ) async {
    if (kReleaseMode) {
      return action();
    }
    final stopwatch = Stopwatch()..start();
    try {
      return await action();
    } finally {
      stopwatch.stop();
      final elapsedMs = stopwatch.elapsedMilliseconds;
      if (elapsedMs >= 100) {
        final severity = elapsedMs >= 500 ? 'critical' : 'warning';
        AppFileLogger.log(
          '[main_stall] operation=$operation ms=$elapsedMs severity=$severity',
          name: 'main_stall',
          level: elapsedMs >= 500 ? 900 : 800,
          diagnostic: true,
        );
      }
    }
  }
}
