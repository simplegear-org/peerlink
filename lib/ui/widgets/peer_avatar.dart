// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../features/profile/application/avatar_service.dart';
import '../theme/app_theme.dart';
import 'local_media_scope.dart';

class PeerAvatar extends StatefulWidget {
  final String peerId;
  final String displayName;
  final AvatarService avatarService;
  final String? imagePath;
  final double size;
  final bool showInitialWhenNoAvatar;
  final bool transparentWhenNoAvatar;
  final Color? backgroundColor;
  final Color? foregroundColor;
  final double borderRadius;
  final BoxFit imageFit;
  final double? fallbackSize;
  final bool isActive;

  const PeerAvatar({
    super.key,
    required this.peerId,
    required this.displayName,
    required this.avatarService,
    this.imagePath,
    this.size = 48,
    this.showInitialWhenNoAvatar = true,
    this.transparentWhenNoAvatar = false,
    this.backgroundColor,
    this.foregroundColor,
    this.borderRadius = 8,
    this.imageFit = BoxFit.cover,
    this.fallbackSize,
    this.isActive = true,
  });

  @override
  State<PeerAvatar> createState() => _PeerAvatarState();
}

class _PeerAvatarState extends State<PeerAvatar> {
  StreamSubscription<String>? _updatesSubscription;

  @override
  void initState() {
    super.initState();
    if (widget.isActive) {
      _subscribe();
    }
  }

  @override
  void didUpdateWidget(covariant PeerAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.avatarService != widget.avatarService ||
        oldWidget.peerId != widget.peerId ||
        oldWidget.isActive != widget.isActive) {
      _updatesSubscription?.cancel();
      if (widget.isActive) {
        _subscribe();
      }
    }
  }

  void _subscribe() {
    if (!widget.isActive) return;
    _updatesSubscription = widget.avatarService.updatesStream.listen((peerId) {
      if (mounted && peerId == widget.peerId) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _updatesSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final path =
        widget.imagePath ??
        widget.avatarService.avatarPathForPeer(widget.peerId);
    return ReadyLocalMedia(
      paths: [path],
      builder: (paths) => _buildAvatar(context, paths[0]),
    );
  }

  Widget _buildAvatar(BuildContext context, String? path) {
    final theme = Theme.of(context);
    final bg = widget.backgroundColor ?? AppTheme.pineSoft;
    final fg = widget.foregroundColor ?? AppTheme.pine;
    final cacheExtent = (widget.size * MediaQuery.devicePixelRatioOf(context))
        .round();

    final avatarFile = _fileForPath(path);
    if (avatarFile != null) {
      final image = Image.file(
        avatarFile,
        width: widget.size,
        // Profile photos keep their natural aspect ratio so the clip rounds
        // the actual image corners rather than an empty square around it.
        height: widget.imageFit == BoxFit.contain ? null : widget.size,
        cacheWidth: cacheExtent,
        cacheHeight: widget.imageFit == BoxFit.contain ? null : cacheExtent,
        fit: widget.imageFit,
        errorBuilder: (context, error, stackTrace) =>
            _fallback(theme, bg, fg, size: widget.fallbackSize ?? widget.size),
      );
      return ClipRRect(
        borderRadius: BorderRadius.circular(widget.borderRadius),
        child: image,
      );
    }

    return _fallback(theme, bg, fg, size: widget.fallbackSize ?? widget.size);
  }

  Widget _fallback(
    ThemeData theme,
    Color bg,
    Color fg, {
    required double size,
  }) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(widget.borderRadius),
        color: widget.transparentWhenNoAvatar ? Colors.transparent : bg,
        border: Border.all(color: AppTheme.stroke),
      ),
      alignment: Alignment.center,
      child: !widget.showInitialWhenNoAvatar
          ? null
          : Text(
              _initial(widget.displayName),
              style: theme.textTheme.titleMedium?.copyWith(
                color: fg,
                fontWeight: FontWeight.w700,
              ),
            ),
    );
  }

  File? _fileForPath(String? path) {
    final value = path?.trim();
    if (value == null || value.isEmpty) {
      return null;
    }
    // Do not stat the filesystem from build: this widget is used in scrolling
    // lists. Image.file handles a stale path through errorBuilder instead.
    return File(value);
  }

  String _initial(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return '?';
    }
    return trimmed.substring(0, 1).toUpperCase();
  }
}
