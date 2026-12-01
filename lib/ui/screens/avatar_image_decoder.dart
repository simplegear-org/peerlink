// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// Crop preview owns the returned image; encoded/codec handles live only here.
abstract final class AvatarImageDecoder {
  static const maxSourceBytes = 20 * 1024 * 1024;
  static const maxSourcePixels = 100 * 1000 * 1000;
  static const maxSourceEdge = 20000;
  static const previewEdge = 1280;

  static Future<ui.Image> decode(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > maxSourceBytes) {
      throw const FormatException('Avatar source exceeds image limits');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      if (width <= 0 ||
          height <= 0 ||
          width > maxSourceEdge ||
          height > maxSourceEdge ||
          width * height > maxSourcePixels) {
        throw const FormatException('Avatar dimensions exceed image limits');
      }
      final scale = math.min(1.0, previewEdge / math.max(width, height));
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (width * scale).round()),
        targetHeight: math.max(1, (height * scale).round()),
      );
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }
}
