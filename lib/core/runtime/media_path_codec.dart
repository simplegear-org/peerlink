// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

/// Durable managed-media references; absolute paths are runtime/legacy input.
class MediaPathCodec {
  const MediaPathCodec(this.mediaRoot, {this.legacyLookup});
  final String? Function(String path)? legacyLookup;
  final String mediaRoot;
  static const prefix = 'media:v1:';
  static const objectPrefix = 'media:v2:';

  String? encode(String? path) {
    if (path == null || path.isEmpty) return path;
    if (path.startsWith(objectPrefix)) {
      _objectId(path.substring(objectPrefix.length));
      return path;
    }
    if (path.startsWith(prefix)) {
      _validate(path.substring(prefix.length));
      return path;
    }
    if (!path.startsWith('$mediaRoot/')) return path;
    final relative = path.substring(mediaRoot.length + 1);
    if (relative.startsWith('objects/')) {
      final id = relative.split('/').last.replaceFirst(RegExp(r'\.plm$'), '');
      _objectId(id);
      if (relative != 'objects/${id.substring(0, 2)}/$id.plm') {
        throw const FormatException('Invalid encrypted media path');
      }
      return '$objectPrefix$id';
    }
    _validate(relative);
    return '$prefix$relative';
  }

  String? resolve(String? locator) {
    if (locator == null || locator.isEmpty) return locator;
    if (locator.startsWith(objectPrefix)) {
      final id = locator.substring(objectPrefix.length);
      _objectId(id);
      return '$mediaRoot/objects/${id.substring(0, 2)}/$id.plm';
    }
    if (locator.startsWith(prefix)) {
      final relative = locator.substring(prefix.length);
      _validate(relative);
      final current = '$mediaRoot/$relative';
      return File(current).existsSync()
          ? current
          : legacyLookup?.call(locator) ?? current;
    }
    // Rebase legacy avatar references without decoding embedded bytes or network.
    final marker = locator.lastIndexOf('/media/');
    if (marker >= 0 && !locator.startsWith('$mediaRoot/')) {
      final relative = locator.substring(marker + 7);
      _validate(relative);
      final current = '$mediaRoot/$relative';
      if (File(current).existsSync()) return current;
    }
    return legacyLookup?.call(locator) ?? locator;
  }

  Map<String, dynamic> message(
    Map<String, dynamic> json, {
    required bool persist,
  }) {
    final result = Map<String, dynamic>.from(json);
    for (final key in ['localFilePath', 'thumbnailPath']) {
      final path = result[key] as String?;
      // Legacy chat paths are repaired by the Chat local recovery owner.
      result[key] = persist
          ? encode(path)
          : ((path?.startsWith(prefix) == true ||
                    path?.startsWith(objectPrefix) == true)
                ? resolve(path)
                : path);
    }
    return result;
  }

  void _objectId(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid encrypted media locator');
    }
  }

  void _validate(String relative) {
    if (relative.contains('\\') ||
        relative.contains('\u0000') ||
        relative
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw FormatException('Invalid managed media locator');
    }
  }
}
