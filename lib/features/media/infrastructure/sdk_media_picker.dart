// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../../../core/runtime/app_file_logger.dart';
import '../../../core/runtime/diagnostic_privacy.dart';
import '../application/local_media_access.dart';
import '../application/media_picker_access.dart';

/// One foreground composition instance serializes selection through handoff.
/// SDK callbacks that fail before returning a path cannot be attributed here.
class SdkMediaPicker implements MediaPickerAccess {
  SdkMediaPicker({
    required this.importer,
    required this.access,
    Future<List<PlatformFile>> Function(FileType)? pickFiles,
  }) : _pickFiles =
           pickFiles ??
           ((type) => FilePicker.pickFiles(
             type: type,
             darwinOptions: const DarwinOptions(
               assetRepresentationMode: DarwinAssetRepresentationMode.current,
             ),
           ));
  final PickedMediaImport importer;
  final LocalMediaAccess access;
  final Future<List<PlatformFile>> Function(FileType) _pickFiles;
  Future<void> _tail = Future.value();
  int _pending = 0;

  @override
  Future<List<PickedMediaFile>> pickMedia({
    required MediaPickerKind kind,
    required int maxBytes,
    void Function(bool preparing)? onPreparationChanged,
    Future<void> Function(PreparingMediaFile file)? onPreparingFile,
  }) {
    if (_pending >= 2) return Future.error(StateError('Media picker busy'));
    _pending++;
    final operation = _tail
        .then(
          (_) => _pick(kind, maxBytes, onPreparationChanged, onPreparingFile),
        )
        .whenComplete(() {
          _pending--;
        });
    _tail = operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace _) {
        AppFileLogger.log(
          '[media] picker operation failed type=${mediaFailureDiagnosticType(error)}',
          error: error,
        );
      },
    );
    return operation;
  }

  Future<List<PickedMediaFile>> _pick(
    MediaPickerKind kind,
    int maxBytes,
    void Function(bool preparing)? onPreparationChanged,
    Future<void> Function(PreparingMediaFile file)? onPreparingFile,
  ) async {
    final files = await _pickFiles(switch (kind) {
      MediaPickerKind.image => FileType.image,
      MediaPickerKind.media => FileType.media,
      MediaPickerKind.audio => FileType.audio,
      MediaPickerKind.document => FileType.any,
    });
    if (files.isEmpty) {
      AppFileLogger.log('[media] picker cancelled');
      return [];
    }
    final result = <PickedMediaFile>[];
    onPreparationChanged?.call(true);
    try {
      for (final file in files) {
        final path = file.path;
        if (path == null || path.isEmpty) continue;
        final size = await file.length();
        if (size == null || size > maxBytes) {
          // No canonical equivalent: leave rejected SDK bytes untouched.
          throw const FormatException('Picked media exceeds source limits');
        }
        final ownership = await _ownership(path);
        AppFileLogger.log(
          ownership == PickedMediaOwnership.sdkTemporaryCopy
              ? '[media] picker sdk copy handoff'
              : '[media] picker external source preserved',
        );
        final timing = Stopwatch()..start();
        final importing = importer.importPickedMedia(
          PickedMediaSource(
            path: await File(path).resolveSymbolicLinks(),
            name: file.name,
            ownership: ownership,
          ),
          maxBytes,
        );
        // Subscribe to both futures immediately. Import failure cannot leave an
        // unhandled future or strand the already-visible preparing Chat row.
        await Future.wait<Object?>([
          importing,
          if (onPreparingFile != null)
            Future.sync(
              () => onPreparingFile(
                PreparingMediaFile(
                  name: file.name,
                  size: size,
                  canonicalPath: importing,
                ),
              ),
            ),
        ]);
        final canonical = await importing;
        AppFileLogger.log(
          '[media] timing stage=picker_import elapsed_ms=${timing.elapsedMilliseconds}',
          diagnostic: true,
        );
        result.add(
          PickedMediaFile(
            path: canonical,
            name: file.name,
            size: size,
            readAsBytes: () async {
              final lease = await access.acquireMedia(canonical);
              if (lease == null) throw StateError('Picked media unavailable');
              try {
                return await File(lease.path).readAsBytes();
              } finally {
                await lease.release();
              }
            },
          ),
        );
      }
      return result;
    } finally {
      onPreparationChanged?.call(false);
    }
  }

  Future<PickedMediaOwnership> _ownership(String path) async {
    if (!Platform.isIOS && !Platform.isAndroid) {
      return PickedMediaOwnership.externalOrUnknown;
    }
    final file = File(path);
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return PickedMediaOwnership.externalOrUnknown;
    }
    final root = Platform.isIOS
        ? Directory.systemTemp
        : await getTemporaryDirectory();
    final resolvedRoot = await root.resolveSymbolicLinks();
    final resolved = await file.resolveSymbolicLinks();
    final relative = resolved.startsWith('$resolvedRoot/')
        ? resolved.substring(resolvedRoot.length + 1)
        : '';
    // Actual pinned plugin layouts. Never authorize arbitrary descendants.
    final owned = Platform.isIOS
        ? RegExp(
            r'^peerlink-picker-v1/[A-Fa-f0-9-]{36}/[^/]+$',
          ).hasMatch(relative)
        : RegExp(r'^file_picker/[0-9]+/[^/]+$').hasMatch(relative);
    return owned
        ? PickedMediaOwnership.sdkTemporaryCopy
        : PickedMediaOwnership.externalOrUnknown;
  }
}
