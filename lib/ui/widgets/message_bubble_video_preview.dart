// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/runtime/diagnostic_log.dart' as diag;
import 'package:peerlink/features/chat/domain/message.dart';

class MessageVideoPreview extends StatelessWidget {
  static final Set<String> _loggedFrames = <String>{};

  final Message message;
  final bool hasLocalFile;

  const MessageVideoPreview({
    super.key,
    required this.message,
    required this.hasLocalFile,
  });

  @override
  Widget build(BuildContext context) {
    _logFrameState(
      message.thumbnailPath?.isNotEmpty == true
          ? 'thumbnail'
          : 'black-placeholder',
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: AspectRatio(
        aspectRatio: 1,
        child: SizedBox(
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            alignment: Alignment.center,
            children: [
              if (message.thumbnailPath?.isNotEmpty == true)
                Image.file(
                  File(message.thumbnailPath!),
                  fit: BoxFit.cover,
                  cacheWidth: 640,
                  cacheHeight: 440,
                  errorBuilder: (_, _, _) =>
                      const ColoredBox(color: Colors.black),
                )
              else
                const ColoredBox(color: Colors.black),
              Center(
                child: Container(
                  width: 68,
                  height: 68,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.18),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.38),
                    ),
                  ),
                  child: const Icon(
                    Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 46,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _logFrameState(String event) {
    final key = '$event|${message.id}|${message.thumbnailPath ?? ""}';
    if (!_loggedFrames.add(key)) {
      return;
    }
    diag.log(
      '[chat_media] video-preview $event messageId=${message.id} '
      'hasLocalFile=$hasLocalFile thumbnailPresent=${message.thumbnailPath?.isNotEmpty == true} '
      'metadata=redacted',
      name: 'chat',
      level: 900,
    );
    while (_loggedFrames.length > 600) {
      _loggedFrames.remove(_loggedFrames.first);
    }
  }
}
