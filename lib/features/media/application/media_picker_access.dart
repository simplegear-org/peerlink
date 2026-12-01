// SPDX-License-Identifier: MPL-2.0
import 'dart:typed_data';

enum MediaPickerKind { image, media, audio, document }

enum PickedMediaOwnership { sdkTemporaryCopy, externalOrUnknown }

/// Provenance is supplied by the picker adapter, never inferred by presentation.
class PickedMediaSource {
  const PickedMediaSource({
    required this.path,
    required this.name,
    required this.ownership,
  });
  final String path;
  final String name;
  final PickedMediaOwnership ownership;
}

abstract interface class PickedMediaImport {
  Future<String> importPickedMedia(PickedMediaSource source, int maxBytes);
}

abstract interface class MediaPickerAccess {
  Future<List<PickedMediaFile>> pickMedia({
    required MediaPickerKind kind,
    required int maxBytes,
    void Function(bool preparing)? onPreparationChanged,
    Future<void> Function(PreparingMediaFile file)? onPreparingFile,
  });
}

/// Selection metadata can be shown immediately. Only the importer resolves the
/// canonical path; the SDK source path never crosses this application boundary.
class PreparingMediaFile {
  const PreparingMediaFile({
    required this.name,
    required this.size,
    required this.canonicalPath,
  });
  final String name;
  final int size;
  final Future<String> canonicalPath;
}

class PickedMediaFile {
  const PickedMediaFile({
    required this.path,
    required this.name,
    required this.size,
    required this.readAsBytes,
  });
  final String path;
  final String name;
  final int size;
  final Future<Uint8List> Function() readAsBytes;
  String? get extension => name.contains('.') ? name.split('.').last : null;
  Future<int> length() async => size;
}
