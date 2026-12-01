// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import '../../core/runtime/app_file_logger.dart';
import 'package:flutter/widgets.dart';
import '../../features/media/application/local_media_access.dart';
import '../../features/media/application/media_picker_access.dart';
import '../../features/media/application/media_playback_access.dart';

/// Presentation depends on the narrow on-demand application port.
class LocalMediaScope extends InheritedWidget {
  const LocalMediaScope({
    super.key,
    required this.access,
    this.picker,
    this.playback,
    required super.child,
  });
  final LocalMediaAccess access;
  final MediaPickerAccess? picker;
  final MediaPlaybackAccess? playback;
  static MediaPlaybackAccess? playbackOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<LocalMediaScope>()?.playback;
  static MediaPickerAccess pickerOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<LocalMediaScope>()?.picker ??
      (throw StateError('Media picker unavailable'));
  static LocalMediaAccess? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<LocalMediaScope>()?.access;
  static Future<LocalMediaLease?> acquireShared(
    BuildContext context,
    String? path,
  ) {
    final access = maybeOf(context);
    return access is SharedMediaAccess
        ? (access as SharedMediaAccess).acquireSharedMedia(path)
        : access?.acquireMedia(path) ?? Future.value();
  }

  @override
  bool updateShouldNotify(LocalMediaScope oldWidget) =>
      access != oldWidget.access ||
      picker != oldWidget.picker ||
      playback != oldWidget.playback;
}

class ReadyLocalMedia extends StatefulWidget {
  const ReadyLocalMedia({
    super.key,
    required this.paths,
    required this.builder,
  });
  final List<String?> paths;
  final Widget Function(List<String?> paths) builder;
  @override
  State<ReadyLocalMedia> createState() => _ReadyLocalMediaState();
}

class _ReadyLocalMediaState extends State<ReadyLocalMedia> {
  LocalMediaAccess? _access;
  List<String?>? _paths;
  List<LocalMediaLease> _leases = [];
  int _generation = 0;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final access = LocalMediaScope.maybeOf(context);
    if (_paths == null || access != _access) {
      _access = access;
      unawaited(_load(++_generation));
    }
  }

  @override
  void didUpdateWidget(ReadyLocalMedia oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.paths.join('\u0000') != widget.paths.join('\u0000')) {
      _paths = null;
      unawaited(_load(++_generation));
    }
  }

  Future<void> _load(int generation) async {
    final result = <String?>[];
    final leases = <LocalMediaLease>[];
    for (final path in widget.paths) {
      try {
        if (_access == null) {
          result.add(path);
        } else {
          final lease = await _access!.acquireMedia(path);
          if (lease != null) leases.add(lease);
          result.add(lease?.path);
        }
      } catch (_) {
        AppFileLogger.log('[media] presentation open failed');
        result.add(null);
      } // Terminal local failure; never Relay retry.
    }
    if (mounted && generation == _generation) {
      final previous = _leases;
      _leases = leases;
      setState(() => _paths = result);
      for (final lease in previous) {
        await lease.release();
      }
    } else {
      for (final lease in leases) {
        await lease.release();
      }
    }
  }

  @override
  void dispose() {
    for (final lease in _leases) {
      unawaited(
        lease.release().catchError((Object _) {
          AppFileLogger.log('[media] lease cleanup failed');
        }),
      );
    }
    _generation++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(_paths ?? List<String?>.filled(widget.paths.length, null));
}
