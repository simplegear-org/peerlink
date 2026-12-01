// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:peerlink/core/calls/call_models.dart';
import 'call_proximity_port.dart';

/// Calls owns temporary media policy; native code owns only the sensor lease.
class CallProximityController {
  CallProximityController({
    required CallProximityPort port,
    required CallState Function() getState,
    required void Function(bool near) publishNear,
    required Future<void> Function(bool enabled) setSpeaker,
    required Future<void> Function(bool enabled) setVideo,
    required void Function(String message) log,
    this.debounce = const Duration(milliseconds: 180),
  }) : _port = port,
       _getState = getState,
       _publishNear = publishNear,
       _setSpeaker = setSpeaker,
       _setVideo = setVideo,
       _log = log {
    _subscription = _port.nearEar.listen(
      _onSensor,
      onError: _sensorFailed,
      onDone: () => _sensorFailed(StateError('closed')),
    );
  }

  final CallProximityPort _port;
  final CallState Function() _getState;
  final void Function(bool) _publishNear;
  final Future<void> Function(bool) _setSpeaker;
  final Future<void> Function(bool) _setVideo;
  final void Function(String) _log;
  final Duration debounce;
  late final StreamSubscription<bool> _subscription;
  Future<void> _sensorQueue = Future<void>.value();
  bool _sensorChanging = false;
  String? _desiredSensorSession;
  int _sensorRevision = 0;
  int _sensorAppliedRevision = 0;
  bool _applying = false;
  Timer? _debounceTimer;
  String? _session;
  bool _monitoring = false;
  bool _near = false;
  bool _disposed = false;
  bool _sensorUnavailable = false;
  int _generation = 0;
  int _revision = 0;
  int _appliedRevision = 0;
  ({bool video, bool speaker})? _restore;

  bool get nearEar => _near;

  void _sensorFailed(Object error) {
    if (_disposed) return;
    _debounceTimer?.cancel();
    _generation++;
    _revision++;
    _appliedRevision = _revision;
    _restore = null;
    _near = false;
    _sensorUnavailable = true;
    // Expose controls again, but never enable a camera on unknown sensor state.
    _publishNear(false);
    sync(_getState());
    _log('proximity:sensor failed category=${error.runtimeType}');
  }

  void rememberSpeakerPreference(bool enabled) {
    final restore = _restore;
    if (restore == null || _near) return;
    _restore = (video: restore.video, speaker: enabled);
    _revision++;
  }

  void rememberVideoPreference(bool enabled) {
    final restore = _restore;
    if (restore == null || _near) return;
    _restore = (video: enabled, speaker: restore.speaker);
    _revision++;
  }

  void sync(CallState state) {
    if (_disposed) return;
    final live = state.isActive || state.isRecovering;
    final session = live && state.callId != null && state.peerId != null
        ? '${state.peerId}:${state.callId}'
        : null;
    final sessionChanged = _session != session;
    if (sessionChanged) {
      _sensorUnavailable = false;
      _session = session;
      _generation++;
      _debounceTimer?.cancel();
      _restore = null;
      _near = false;
      _revision++;
      _appliedRevision = _revision;
    }
    final monitor =
        !_sensorUnavailable &&
        session != null &&
        (state.localVideoEnabled ||
            state.remoteVideoEnabled ||
            _restore != null);
    if (_monitoring != monitor || (monitor && sessionChanged)) {
      _monitoring = monitor;
      _requestMonitoring(monitor ? session : null);
    }
    _drain();
  }

  void _requestMonitoring(String? session) {
    _desiredSensorSession = session;
    _sensorRevision++;
    if (_sensorChanging) return;
    _sensorChanging = true;
    _sensorQueue = _configureSensor();
  }

  Future<void> _configureSensor() async {
    try {
      do {
        final revision = _sensorRevision;
        final session = _disposed ? null : _desiredSensorSession;
        try {
          if (session == null) {
            await _port.stop();
          } else {
            await _port.start(session);
          }
        } catch (error) {
          _log('proximity:monitor failed category=${error.runtimeType}');
        }
        _sensorAppliedRevision = revision;
      } while (_sensorAppliedRevision != _sensorRevision);
    } finally {
      _sensorChanging = false;
    }
  }

  void _onSensor(bool near) {
    if (_disposed || !_monitoring) return;
    _debounceTimer?.cancel();
    final generation = _generation;
    _debounceTimer = Timer(debounce, () {
      if (_disposed ||
          generation != _generation ||
          !_monitoring ||
          near == _near) {
        return;
      }
      _near = near;
      _revision++;
      // Remember intent before projection/media changes. A disabled camera must
      // never be enabled merely because proximity returns to far.
      if (near && _restore == null) {
        final state = _getState();
        _restore = (video: state.localVideoEnabled, speaker: state.speakerOn);
      }
      _publishNear(near);
      _drain();
    });
  }

  bool _current(int generation) =>
      !_disposed &&
      generation == _generation &&
      _session != null &&
      (_getState().isActive || _getState().isRecovering);

  void _drain() {
    if (_disposed ||
        _applying ||
        _session == null ||
        _revision == _appliedRevision ||
        _getState().videoToggleInProgress) {
      return;
    }
    _applying = true;
    unawaited(
      _apply()
          .catchError((Object error) {
            _appliedRevision = _revision;
            _log('proximity:operation failed category=${error.runtimeType}');
          })
          .whenComplete(() {
            _applying = false;
            _drain();
          }),
    );
  }

  Future<void> _apply() async {
    final generation = _generation;
    final revision = _revision;
    final restore = _restore;
    if (restore == null) {
      _appliedRevision = revision;
      return;
    }
    final targetNear = _near;
    try {
      final speaker = targetNear ? false : restore.speaker;
      if (_getState().speakerOn != speaker) await _setSpeaker(speaker);
      if (!_current(generation) || revision != _revision) return;
      final video = targetNear ? false : restore.video;
      if (_getState().videoToggleInProgress) return;
      if (_getState().localVideoEnabled != video) await _setVideo(video);
      if (!_current(generation) || revision != _revision) return;
      _appliedRevision = revision;
      if (!targetNear) {
        _restore = null;
        sync(_getState());
      }
    } catch (error) {
      // No timer/statistics-driven retry storm on a failed native/media effect.
      if (_current(generation) && revision == _revision) {
        _appliedRevision = revision;
      }
      _log('proximity:media failed category=${error.runtimeType}');
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _generation++;
    _debounceTimer?.cancel();
    _restore = null;
    _requestMonitoring(null);
    await _subscription.cancel();
    await _sensorQueue;
  }
}
