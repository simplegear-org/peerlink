// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';

import '../../features/media/application/media_picker_access.dart';
import '../widgets/local_media_scope.dart';
import 'package:flutter/material.dart';

import '../../features/profile/application/avatar_service.dart';
import '../localization/app_strings.dart';
import 'avatar_capture_screen.dart';
import 'avatar_crop_screen.dart';
import 'avatar_image_decoder.dart';

class SettingsScreenAvatarActions {
  final AvatarService avatarService;
  final bool Function() isMounted;

  bool _busy = false;

  SettingsScreenAvatarActions({
    required this.avatarService,
    required this.isMounted,
  });

  Future<void> showAvatarActions(BuildContext context) async {
    if (_busy) return;
    _busy = true;
    try {
      await _showAvatarActions(context);
    } catch (_) {
      if (isMounted() && context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.strings.imageLoadError)));
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _showAvatarActions(BuildContext context) async {
    final hasAvatar = (avatarService.localAvatarPath ?? '').isNotEmpty;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.camera_alt_rounded),
                title: Text(sheetContext.strings.takePhoto),
                onTap: () => Navigator.of(sheetContext).pop('camera'),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: Text(sheetContext.strings.chooseFromGallery),
                onTap: () => Navigator.of(sheetContext).pop('gallery'),
              ),
              if (hasAvatar)
                ListTile(
                  leading: const Icon(Icons.delete_outline_rounded),
                  title: Text(sheetContext.strings.deleteAvatar),
                  onTap: () => Navigator.of(sheetContext).pop('delete'),
                ),
            ],
          ),
        );
      },
    );
    if (!isMounted() || action == null) {
      return;
    }
    if (action == 'camera') {
      if (!context.mounted) {
        return;
      }
      await _captureAvatar(context);
      return;
    }
    if (action == 'gallery') {
      if (!context.mounted) {
        return;
      }
      await _pickAvatarFromGallery(context);
      return;
    }
    if (action == 'delete') {
      if (!context.mounted) {
        return;
      }
      await _confirmDeleteAvatar(context);
    }
  }

  Future<void> _captureAvatar(BuildContext context) async {
    final rawBytes = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(builder: (_) => const AvatarCaptureScreen()),
    );
    if (!isMounted() || rawBytes == null || rawBytes.isEmpty) {
      return;
    }
    if (!context.mounted) {
      return;
    }
    await _processAvatarBytes(context, rawBytes);
  }

  Future<void> _pickAvatarFromGallery(BuildContext context) async {
    final files = await LocalMediaScope.pickerOf(context).pickMedia(
      kind: MediaPickerKind.image,
      maxBytes: AvatarImageDecoder.maxSourceBytes,
    );
    if (!isMounted() || files.isEmpty) {
      return;
    }
    final selected = files.first;
    final sourceLength = await selected.length();
    if (sourceLength > AvatarImageDecoder.maxSourceBytes) {
      throw const FormatException('Avatar source exceeds image limits');
    }
    final bytes = await selected.readAsBytes();
    if (!isMounted() || bytes.isEmpty) {
      return;
    }
    if (!context.mounted) {
      return;
    }
    await _processAvatarBytes(context, bytes);
  }

  Future<void> _processAvatarBytes(
    BuildContext context,
    Uint8List sourceBytes,
  ) async {
    if (sourceBytes.isEmpty ||
        sourceBytes.length > AvatarImageDecoder.maxSourceBytes) {
      throw const FormatException('Avatar source exceeds image limits');
    }
    final croppedBytes = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(
        builder: (_) => AvatarCropScreen(sourceBytes: sourceBytes),
      ),
    );
    if (!isMounted() || croppedBytes == null || croppedBytes.isEmpty) {
      return;
    }
    try {
      await avatarService.setLocalAvatar(croppedBytes, mimeType: 'image/png');
      if (!isMounted() || !context.mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.avatarUpdated)));
    } catch (error) {
      if (!isMounted() || !context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.avatarSaveError(error))),
      );
    }
  }

  Future<void> _confirmDeleteAvatar(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final strings = dialogContext.strings;
        return AlertDialog(
          title: Text(strings.deleteAvatarTitle),
          content: Text(strings.deleteAvatarDescription),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.red.shade600,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(strings.delete),
            ),
          ],
        );
      },
    );
    if (confirmed != true) {
      return;
    }
    await avatarService.clearLocalAvatar();
    if (!isMounted() || !context.mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.strings.avatarDeleted)));
  }
}
