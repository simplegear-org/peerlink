// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import 'dart:async';
import '../platform/android_startup_diagnostic_sink.dart';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import 'app_file_logger.dart';

/// Sanitized, comparable startup markers for device-level diagnosis.
///
/// This is deliberately a runtime diagnostic seam, not startup orchestration:
/// callers state their platform execution role and no application data is
/// collected or retained here.
class StartupDiagnostics {
  StartupDiagnostics._();

  static final Stopwatch _monotonicClock = Stopwatch()..start();

  static void mark(String stage, {required String engineRole}) {
    final isolate = Isolate.current;
    final isolateId =
        isolate.debugName ?? 'isolate-${identityHashCode(isolate)}';
    int? rssBytes;
    try {
      rssBytes = ProcessInfo.currentRss;
    } catch (_) {
      // RSS is a best-effort VM metric and is unavailable on some targets.
    }

    final marker = format(
      stage: stage,
      engineRole: engineRole,
      platform: Platform.operatingSystem,
      processId: pid,
      isolateId: isolateId,
      monotonicMicros: _monotonicClock.elapsedMicroseconds,
      rssBytes: rssBytes,
    );
    AppFileLogger.log(marker, name: 'startup_diag', diagnostic: true);
    if (Platform.isAndroid &&
        engineRole == 'foreground' &&
        const {
          'ui_shell:create',
          'ui_shell:ready',
          'network_runtime:start',
          'network_runtime:done',
          'network_capabilities:bind:start',
          'network_capabilities:bind:done',
        }.contains(stage)) {
      unawaited(const AndroidStartupDiagnosticSink().emit(marker));
    }
  }

  @visibleForTesting
  static String format({
    required String stage,
    required String engineRole,
    required String platform,
    required int processId,
    required String isolateId,
    required int monotonicMicros,
    required int? rssBytes,
  }) {
    return '[startup_diag] '
        'stage=$stage '
        'platform=$platform '
        'pid=$processId '
        'isolate=$isolateId '
        'engine=$engineRole '
        'monotonic_us=$monotonicMicros '
        'rss_bytes=${rssBytes ?? 'unavailable'}';
  }
}
