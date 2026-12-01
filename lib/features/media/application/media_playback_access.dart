// SPDX-License-Identifier: MPL-2.0

/// Platform audio focus/routing admission before a media decoder starts.
abstract interface class MediaPlaybackAccess {
  Future<void> preparePlayback();
}
