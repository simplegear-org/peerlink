import 'package:flutter/material.dart';
import 'package:peerlink/app/composition/app_dependencies.dart';
import 'package:peerlink/app/composition/app_local_dependencies.dart';
import 'package:peerlink/app/runtime/runtime_binding.dart';
import 'package:peerlink/core/runtime/startup_diagnostics.dart';
import 'package:peerlink/ui/ui_app.dart';

/// Persistent application presentation root. It is created once after local
/// storage is available and receives network capabilities later.
class UiShell extends StatefulWidget {
  const UiShell({
    super.key,
    required this.base,
    required this.local,
    required this.runtime,
  });

  final AppBaseDependencies base;
  final AppLocalDependencies local;
  final RuntimeBinding runtime;

  @override
  State<UiShell> createState() => _UiShellState();
}

class _UiShellState extends State<UiShell> {
  final ValueNotifier<int> _selectedTab = ValueNotifier<int>(1);

  @override
  void initState() {
    super.initState();
    StartupDiagnostics.mark('ui_shell:create', engineRole: 'foreground');
    StartupDiagnostics.mark('ui_shell:ready', engineRole: 'foreground');
  }

  @override
  void dispose() {
    _selectedTab.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UiApp(
    base: widget.base,
    local: widget.local,
    runtime: widget.runtime,
    selectedTab: _selectedTab,
  );
}
