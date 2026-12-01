// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:developer' as developer;
import 'dart:ui' show FrameTiming;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Bounded, local UI-performance diagnostics.
///
/// It is deliberately app-owned and enabled only in debug/profile builds. The
/// emitted aggregate contains fixed screen labels and durations/counts only;
/// it never receives peer IDs, message text, paths, or media data.
class UiPerformanceTelemetry {
  UiPerformanceTelemetry({bool? enabled})
    : _enabled = enabled ?? (kDebugMode || kProfileMode);

  final bool _enabled;
  final Set<UiPerformanceScreenSession> _sessions =
      <UiPerformanceScreenSession>{};
  bool _isObservingFrames = false;

  bool get isEnabled => _enabled;

  UiPerformanceScreenSession openScreen(String screen) {
    final session = UiPerformanceScreenSession._(this, screen);
    if (!_enabled) {
      return session;
    }
    _sessions.add(session);
    if (!_isObservingFrames) {
      WidgetsBinding.instance.addTimingsCallback(_handleFrameTimings);
      _isObservingFrames = true;
    }
    return session;
  }

  void _close(UiPerformanceScreenSession session) {
    _sessions.remove(session);
    if (_isObservingFrames && _sessions.isEmpty) {
      WidgetsBinding.instance.removeTimingsCallback(_handleFrameTimings);
      _isObservingFrames = false;
    }
  }

  void _handleFrameTimings(List<FrameTiming> timings) {
    for (final timing in timings) {
      for (final session in _sessions) {
        session._recordFrame(timing);
      }
    }
  }

  void dispose() {
    if (_isObservingFrames) {
      WidgetsBinding.instance.removeTimingsCallback(_handleFrameTimings);
      _isObservingFrames = false;
    }
    _sessions.clear();
  }
}

class UiPerformanceScreenSession {
  UiPerformanceScreenSession._(this._owner, this._screen)
    : _openedAt = Stopwatch()..start();

  static const Duration _slowFrameBudget = Duration(milliseconds: 16);
  static const Duration _longUiTaskBudget = Duration(milliseconds: 50);

  final UiPerformanceTelemetry _owner;
  final String _screen;
  final Stopwatch _openedAt;
  Stopwatch? _messageEventAt;
  int? _firstUsefulFrameMs;
  bool _firstUsefulFrameRecorded = false;
  bool _closed = false;
  int _slowBuildFrames = 0;
  int _slowRasterFrames = 0;
  int _longUiFrames = 0;
  int _listRebuilds = 0;
  int _imageDecodeRequests = 0;
  int _imageCacheMisses = 0;
  int _messagePaints = 0;
  int _worstBuildMs = 0;
  int _worstRasterMs = 0;
  int _worstMessagePaintMs = 0;

  bool get isEnabled => _owner.isEnabled;

  void markFirstUsefulFrame() {
    if (!isEnabled || _firstUsefulFrameRecorded || _closed) {
      return;
    }
    _firstUsefulFrameRecorded = true;
    _firstUsefulFrameMs = _openedAt.elapsedMilliseconds;
  }

  void recordListRebuild() {
    if (isEnabled && !_closed) _listRebuilds++;
  }

  void recordImageDecodeRequest({required bool cacheMiss}) {
    if (!isEnabled || _closed) return;
    _imageDecodeRequests++;
    if (cacheMiss) _imageCacheMisses++;
  }

  void markMessageEvent() {
    if (isEnabled && !_closed) _messageEventAt = Stopwatch()..start();
  }

  void markMessageRowPainted() {
    final event = _messageEventAt;
    if (!isEnabled || _closed || event == null) return;
    _messagePaints++;
    _worstMessagePaintMs = _worstMessagePaintMs > event.elapsedMilliseconds
        ? _worstMessagePaintMs
        : event.elapsedMilliseconds;
    _messageEventAt = null;
  }

  void _recordFrame(FrameTiming timing) {
    if (_closed) return;
    final build = timing.buildDuration;
    final raster = timing.rasterDuration;
    if (build > _slowFrameBudget) _slowBuildFrames++;
    if (raster > _slowFrameBudget) _slowRasterFrames++;
    if (timing.totalSpan > _longUiTaskBudget) _longUiFrames++;
    _worstBuildMs = _worstBuildMs > build.inMilliseconds
        ? _worstBuildMs
        : build.inMilliseconds;
    _worstRasterMs = _worstRasterMs > raster.inMilliseconds
        ? _worstRasterMs
        : raster.inMilliseconds;
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    _owner._close(this);
    if (!isEnabled) return;
    developer.log(
      '[ui_perf] screen=$_screen openToFirstUsefulMs=${_firstUsefulFrameMs ?? -1} '
      'slowBuild=$_slowBuildFrames slowRaster=$_slowRasterFrames '
      'longUiFrames=$_longUiFrames listRebuilds=$_listRebuilds '
      'imageDecodeRequests=$_imageDecodeRequests imageCacheMisses=$_imageCacheMisses '
      'messageEventToPaintCount=$_messagePaints '
      'worstMessageEventToPaintMs=$_worstMessagePaintMs '
      'worstBuildMs=$_worstBuildMs worstRasterMs=$_worstRasterMs',
      name: 'ui_perf',
      level: 800,
    );
  }
}
