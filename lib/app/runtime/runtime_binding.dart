import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:peerlink/app/composition/app_dependencies.dart';
import 'package:peerlink/app/composition/network_runtime_state.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';

enum RuntimeBindingPhase { notBound, binding, bound }

/// Single foreground attachment owner. Creation failures are retryable and
/// never dispose the independently owned local presentation graph.
class RuntimeBinding extends ChangeNotifier {
  AppDependencies? _dependencies;
  Future<AppDependencies>? _creation;
  NetworkRuntimeState _state = NetworkRuntimeState.initializing;
  RuntimeBindingPhase _phase = RuntimeBindingPhase.notBound;
  bool _disposed = false;

  AppDependencies? get dependencies => _dependencies;
  NetworkRuntimeState get state => _state;
  RuntimeBindingPhase get phase => _phase;
  bool get isBound => _phase == RuntimeBindingPhase.bound;

  void markOffline() => _setState(NetworkRuntimeState.offline);
  void markDegraded() => _setState(NetworkRuntimeState.degraded);

  Future<AppDependencies> createAndBind(
    Future<AppDependencies> Function() create,
  ) {
    if (_disposed) return Future.error(StateError('RuntimeBinding disposed'));
    final bound = _dependencies;
    if (bound != null) return Future.value(bound);
    return _creation ??= _createAndBind(create);
  }

  Future<AppDependencies> _createAndBind(
    Future<AppDependencies> Function() create,
  ) async {
    _phase = RuntimeBindingPhase.binding;
    _setState(NetworkRuntimeState.retrying);
    try {
      final dependencies = await create();
      if (_disposed) {
        await dependencies.network.dispose();
        dependencies.networkRuntimeState.dispose();
        throw StateError('RuntimeBinding disposed during creation');
      }
      bind(dependencies);
      return dependencies;
    } catch (_) {
      _phase = RuntimeBindingPhase.notBound;
      markDegraded();
      rethrow;
    } finally {
      _creation = null;
    }
  }

  void bind(AppDependencies dependencies) {
    if (_disposed) throw StateError('RuntimeBinding disposed');
    if (identical(_dependencies, dependencies)) return;
    if (_dependencies != null) {
      throw StateError('A different foreground runtime is already bound');
    }
    StartupDiagnostics.mark(
      'network_capabilities:bind:start',
      engineRole: 'foreground',
    );
    final local = dependencies.local;
    final node = dependencies.nodeFacade;
    local.identity.bind(node);
    local.messaging.bind(node);
    local.network.bind(node);
    local.calls.bind(node);
    local.moderation.bind(node);
    local.events.bind(node);
    local.ui.chatController.attachNetwork();
    _dependencies = dependencies;
    _phase = RuntimeBindingPhase.bound;
    _state = NetworkRuntimeState.initializing;
    StartupDiagnostics.mark(
      'network_capabilities:bind:done',
      engineRole: 'foreground',
    );
    notifyListeners();
  }

  void _setState(NetworkRuntimeState next) {
    if (_disposed || _state == next) return;
    _state = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _dependencies = null;
    super.dispose();
  }
}
