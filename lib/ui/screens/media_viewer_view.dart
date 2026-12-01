// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../core/runtime/app_file_logger.dart';
import '../localization/app_strings.dart';
import 'package:peerlink/features/chat/domain/message.dart';
import '../theme/app_theme.dart';
import '../widgets/message_file_availability_cache.dart';
import 'media_viewer_styles.dart';
import '../widgets/local_media_scope.dart';
import '../../features/media/application/local_media_access.dart';

class MediaImageViewer extends StatefulWidget {
  final Message message;

  const MediaImageViewer({super.key, required this.message});

  @override
  State<MediaImageViewer> createState() => _MediaImageViewerState();
}

class _MediaImageViewerState extends State<MediaImageViewer> {
  bool? _hasLocalFile;
  File? _thumbnail;
  int _availabilityGeneration = 0;

  Message get message => widget.message;

  @override
  void initState() {
    super.initState();
    _resolveFileAvailability();
  }

  @override
  void didUpdateWidget(covariant MediaImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.localFilePath != widget.message.localFilePath ||
        oldWidget.message.thumbnailPath != widget.message.thumbnailPath) {
      _resolveFileAvailability();
    }
  }

  Future<void> _resolveFileAvailability() async {
    final generation = ++_availabilityGeneration;
    final localPath = message.localFilePath;
    final thumbnailPath = message.thumbnailPath;
    final results = await Future.wait<bool>([
      MessageFileAvailabilityCache.exists(localPath),
      MessageFileAvailabilityCache.exists(thumbnailPath),
    ]);
    if (!mounted || generation != _availabilityGeneration) {
      return;
    }
    setState(() {
      _hasLocalFile = results[0];
      _thumbnail = results[1] ? message.thumbnailFile : null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bytes = message.fileBytes;
    final localFile = _hasLocalFile == true ? message.localFile : null;
    if (localFile != null) {
      final cacheWidth = _imageCacheWidth(context);
      return InteractiveViewer(
        minScale: MediaViewerStyles.imageMinScale,
        maxScale: MediaViewerStyles.imageMaxScale,
        child: Center(
          child: Image.file(
            localFile,
            fit: BoxFit.contain,
            cacheWidth: cacheWidth,
            filterQuality: FilterQuality.medium,
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (wasSynchronouslyLoaded || frame != null) {
                return child;
              }
              return Stack(
                fit: StackFit.expand,
                children: [
                  if (_thumbnail != null)
                    Image.file(
                      _thumbnail!,
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.low,
                    ),
                  const ColoredBox(color: Color(0x66000000)),
                  const Center(child: _MediaLoadingIndicator()),
                ],
              );
            },
            errorBuilder: (context, error, stackTrace) => Text(
              context.strings.imageUnavailable,
              style: const TextStyle(color: Colors.white70),
            ),
          ),
        ),
      );
    }

    if (bytes == null && _hasLocalFile != false) {
      return const Center(child: _MediaLoadingIndicator());
    }

    if (bytes == null) {
      return Center(
        child: Text(
          context.strings.imageUnavailable,
          style: const TextStyle(color: Colors.white70),
        ),
      );
    }

    return InteractiveViewer(
      minScale: MediaViewerStyles.imageMinScale,
      maxScale: MediaViewerStyles.imageMaxScale,
      child: Center(
        child: Image.memory(
          bytes,
          fit: BoxFit.contain,
          cacheWidth: _imageCacheWidth(context),
          filterQuality: FilterQuality.medium,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || frame != null) {
              return child;
            }
            return const Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: Color(0x66000000)),
                Center(child: _MediaLoadingIndicator()),
              ],
            );
          },
        ),
      ),
    );
  }

  int _imageCacheWidth(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final logicalWidth = size.width <= 0 ? 720.0 : size.width;
    return (logicalWidth * pixelRatio).round().clamp(480, 1280);
  }

  @override
  void dispose() {
    _availabilityGeneration++;
    final original = message.localFile;
    if (original != null) {
      FileImage(original).evict().catchError((Object _) {
        AppFileLogger.log('[media] original image eviction failed');
        return false;
      });
    }
    super.dispose();
  }
}

class _MediaLoadingIndicator extends StatefulWidget {
  const _MediaLoadingIndicator();

  @override
  State<_MediaLoadingIndicator> createState() => _MediaLoadingIndicatorState();
}

class _MediaLoadingIndicatorState extends State<_MediaLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 850),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: _controller,
      child: Container(
        width: 46,
        height: 46,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.48),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
        ),
        child: CircularProgressIndicator(
          strokeWidth: 3,
          color: AppTheme.accentSoft,
          backgroundColor: Colors.white.withValues(alpha: 0.18),
        ),
      ),
    );
  }
}

class MediaVideoPage extends StatefulWidget {
  final Message message;

  const MediaVideoPage({super.key, required this.message});

  @override
  State<MediaVideoPage> createState() => _MediaVideoPageState();
}

class _MediaVideoPageState extends State<MediaVideoPage> {
  VideoPlayerController? _videoController;
  Future<void>? _videoInit;
  File? _tempVideoFile;
  LocalMediaLease? _fallbackLease;
  LocalMediaLease? _playbackLease;

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _videoInit ??= _prepareVideo();
  }

  Future<void> _prepareVideo() async {
    try {
      await _prepareVideoSource();
    } catch (_) {
      try {
        await _cleanupVideo();
      } catch (_) {
        AppFileLogger.log('[media_viewer] failed video cleanup deferred');
      }
      rethrow;
    }
  }

  Future<void> _prepareVideoSource() async {
    final bytes = widget.message.fileBytes;
    final localAccess = LocalMediaScope.maybeOf(context);
    await LocalMediaScope.playbackOf(context)?.preparePlayback();
    final ManagedMediaTemporaryAccess? writableAccess =
        localAccess is ManagedMediaTemporaryAccess
        ? localAccess as ManagedMediaTemporaryAccess
        : null;
    // A remote filename must not influence paths inside an owned temporary directory.
    // Canonical media owner provides a restricted extension for fallback.
    final localFile = widget.message.localFile;
    if (localFile != null && await localFile.exists()) {
      _playbackLease = await localAccess?.acquireMedia(localFile.path);
      if (localAccess != null && _playbackLease == null) {
        throw StateError('video_not_loaded');
      }
      final readable = _playbackLease == null
          ? localFile
          : File(_playbackLease!.path);
      final controller = VideoPlayerController.file(readable);
      _tempVideoFile = localFile;
      _videoController = controller;
      await _initializeController(controller, localFile);
      await controller.setLooping(true);
      if (mounted) {
        setState(() {});
      }
      return;
    }

    if (bytes == null) {
      throw StateError('video_not_loaded');
    }

    if (writableAccess == null) {
      throw StateError('Managed media temporary storage unavailable');
    }
    final lease = await writableAccess.createWritableMedia(extension: '.mp4');
    _fallbackLease = lease;
    final file = File(lease.path);
    await file.writeAsBytes(bytes, flush: true);
    _tempVideoFile = file;

    final controller = VideoPlayerController.file(file);
    _videoController = controller;
    await _initializeController(controller, file);
    await controller.setLooping(true);
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _initializeController(
    VideoPlayerController controller,
    File file,
  ) async {
    try {
      await controller.initialize();
      // The video plugin can preserve a stale playAndRecord category. Reassert
      // media routing after its initialization, before any play/resume action.
      if (mounted) await LocalMediaScope.playbackOf(context)?.preparePlayback();
    } catch (error) {
      // Fixed categories only: player exceptions can expose private file paths.
      final category = error is PlatformException
          ? 'platform'
          : error is FileSystemException
          ? 'filesystem'
          : 'unknown';
      AppFileLogger.log('[media_viewer] video init failed category=$category');
      rethrow;
    }
  }

  @override
  void dispose() {
    unawaited(
      () async {
        // Initialization may still be acquiring/writing the lease. Close the
        // decoder before releasing its pin, even if the parent scope disposed.
        try {
          await _videoInit;
        } catch (_) {
          AppFileLogger.log(
            '[media_viewer] disposed video initialization failed',
          );
        }
        await _cleanupVideo();
      }().catchError((Object _) {
        AppFileLogger.log('[media_viewer] video cleanup failed');
      }),
    );
    super.dispose();
  }

  Future<void> _cleanupVideo() async {
    final controller = _videoController;
    _videoController = null;
    try {
      if (controller != null) await controller.dispose();
    } finally {
      try {
        await _fallbackLease?.release();
        _fallbackLease = null;
      } finally {
        await _playbackLease?.release();
        _playbackLease = null;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final initialization = _videoInit;
    if (initialization == null) {
      return Center(
        child: Text(
          context.strings.videoUnavailable,
          style: const TextStyle(color: Colors.white70),
        ),
      );
    }

    return FutureBuilder<void>(
      future: initialization,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return Center(
            child: CircularProgressIndicator(color: AppTheme.accentSoft),
          );
        }

        if (snapshot.hasError || _videoController == null) {
          final error = snapshot.error;
          final isNotLoaded =
              error is StateError && error.message == 'video_not_loaded';
          final errorText = isNotLoaded
              ? context.strings.videoNotLoaded
              : _isUnsupportedHdrVideoError(error)
              ? context.strings.videoCodecUnsupported
              : context.strings.videoSourceUnavailable;
          return _VideoErrorFallback(
            message: context.strings.videoOpenError(errorText),
            file: _tempVideoFile,
          );
        }

        final controller = _videoController!;
        return Stack(
          alignment: Alignment.center,
          children: [
            Center(
              child: AspectRatio(
                aspectRatio: controller.value.aspectRatio == 0
                    ? MediaViewerStyles.fallbackAspectRatio
                    : controller.value.aspectRatio,
                child: VideoPlayer(controller),
              ),
            ),
            ValueListenableBuilder<VideoPlayerValue>(
              valueListenable: controller,
              builder: (context, value, _) {
                final playing = value.isPlaying;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () async {
                    try {
                      if (playing) {
                        await controller.pause();
                      } else {
                        await LocalMediaScope.playbackOf(
                          context,
                        )?.preparePlayback();
                        if (!mounted) return;
                        await controller.play();
                      }
                    } catch (_) {
                      AppFileLogger.log('[media] video playback unavailable');
                    }
                    if (mounted) setState(() {});
                  },
                  child: AnimatedOpacity(
                    opacity: playing ? 0 : 1,
                    duration: const Duration(milliseconds: 180),
                    child: Container(
                      width: MediaViewerStyles.playOverlaySize,
                      height: MediaViewerStyles.playOverlaySize,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: MediaViewerStyles.playIconSize,
                      ),
                    ),
                  ),
                );
              },
            ),
            Positioned(
              left: MediaViewerStyles.controlsPosition.left,
              right: MediaViewerStyles.controlsPosition.right,
              bottom: MediaViewerStyles.controlsPosition.bottom,
              child: ValueListenableBuilder<VideoPlayerValue>(
                valueListenable: controller,
                builder: (context, value, _) {
                  final duration = value.duration;
                  final position = value.position;
                  final totalMs = duration.inMilliseconds;
                  final currentMs = position.inMilliseconds.clamp(
                    0,
                    totalMs <= 0 ? 0 : totalMs,
                  );
                  final sliderMax = totalMs <= 0 ? 1.0 : totalMs.toDouble();
                  final sliderValue = currentMs.toDouble().clamp(
                    0.0,
                    sliderMax,
                  );

                  return Container(
                    padding: MediaViewerStyles.controlsPadding,
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(
                        MediaViewerStyles.controlsRadius,
                      ),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.12),
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            activeTrackColor: AppTheme.accentSoft,
                            inactiveTrackColor: Colors.white24,
                            thumbColor: Colors.white,
                            overlayColor: AppTheme.accentSoft.withValues(
                              alpha: 0.18,
                            ),
                            trackHeight: 3,
                          ),
                          child: Slider(
                            value: sliderValue,
                            max: sliderMax,
                            onChanged: totalMs <= 0
                                ? null
                                : (value) {
                                    controller.seekTo(
                                      Duration(milliseconds: value.round()),
                                    );
                                  },
                          ),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              formatMediaDuration(position),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            Text(
                              formatMediaDuration(duration),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }

  bool _isUnsupportedHdrVideoError(Object? error) {
    final text = error.toString().toLowerCase();
    return text.contains('dolby-vision') ||
        text.contains('dvhe') ||
        text.contains('hdr') ||
        text.contains('no_exceeds_capabilities') ||
        text.contains('mediacodecvideorenderer');
  }
}

class _VideoErrorFallback extends StatefulWidget {
  final String message;
  final File? file;

  const _VideoErrorFallback({required this.message, required this.file});

  @override
  State<_VideoErrorFallback> createState() => _VideoErrorFallbackState();
}

class _VideoErrorFallbackState extends State<_VideoErrorFallback> {
  bool? _canShare;

  @override
  void initState() {
    super.initState();
    _resolveShareAvailability();
  }

  @override
  void didUpdateWidget(covariant _VideoErrorFallback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file?.path != widget.file?.path) {
      _resolveShareAvailability();
    }
  }

  Future<void> _resolveShareAvailability() async {
    final canShare = await MessageFileAvailabilityCache.exists(
      widget.file?.path,
    );
    if (mounted) {
      setState(() => _canShare = canShare);
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final canShare = _canShare == true && file != null;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.message,
              style: const TextStyle(color: Colors.white70),
              textAlign: TextAlign.center,
            ),
            if (canShare) ...[
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: () async {
                  LocalMediaLease? lease;
                  try {
                    lease = await LocalMediaScope.acquireShared(
                      context,
                      file.path,
                    );
                    await SharePlus.instance.share(
                      ShareParams(
                        text: file.uri.pathSegments.last,
                        files: [XFile(lease?.path ?? file.path)],
                      ),
                    );
                  } catch (_) {
                    AppFileLogger.log('[media] share failed');
                  } finally {
                    await lease?.release();
                  }
                },
                icon: const Icon(Icons.open_in_new_rounded),
                label: Text(context.strings.openInAnotherApp),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String formatMediaDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;

  String twoDigits(int value) => value.toString().padLeft(2, '0');

  if (hours > 0) {
    return '${twoDigits(hours)}:${twoDigits(minutes)}:${twoDigits(seconds)}';
  }
  return '${twoDigits(minutes)}:${twoDigits(seconds)}';
}
