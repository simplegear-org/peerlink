// SPDX-License-Identifier: MPL-2.0
import 'dart:io';
import 'package:flutter/services.dart';
import '../application/media_playback_access.dart';

class PlatformMediaPlayback implements MediaPlaybackAccess {
  const PlatformMediaPlayback();
  static const _channel = MethodChannel('peerlink/media_audio/methods');

  @override
  Future<void> preparePlayback() async {
    if (!Platform.isIOS) return;
    await _channel.invokeMethod<void>('preparePlayback');
  }
}
