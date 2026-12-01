// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:peerlink/features/profile/application/peer_profile_read_model.dart';

/// A peer-scoped subscription; hidden tabs do not rebuild on name changes.
class PeerDisplayNameBuilder extends StatefulWidget {
  const PeerDisplayNameBuilder({
    super.key,
    required this.peerId,
    required this.profile,
    required this.builder,
    this.isActive = true,
  });
  final String peerId;
  final PeerProfileReadApi profile;
  final Widget Function(BuildContext context, String displayName) builder;
  final bool isActive;

  @override
  State<PeerDisplayNameBuilder> createState() => _PeerDisplayNameBuilderState();
}

class _PeerDisplayNameBuilderState extends State<PeerDisplayNameBuilder> {
  StreamSubscription<String>? _subscription;
  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(PeerDisplayNameBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profile != widget.profile ||
        oldWidget.peerId != widget.peerId ||
        oldWidget.isActive != widget.isActive) {
      _bind();
    }
  }

  void _bind() {
    _subscription?.cancel();
    _subscription = widget.isActive
        ? widget.profile.updatesStream.listen((id) {
            if (mounted && id == widget.peerId) setState(() {});
          })
        : null;
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(
    context,
    widget.profile.readForPeer(widget.peerId).preferredDisplayName,
  );
}
