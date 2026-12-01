// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../platform/storage_filesystem_protection.dart';
import 'storage_service.dart';
import 'storage_service_paths.dart';
import 'structured_diagnostic.dart';

enum AppLogLevel { errorsOnly, verbose }

class AppFileLogger {
  AppFileLogger._() : _testSinkFactory = null {
    diagnostics = DiagnosticLogger(
      console: (line) => developer.log(line, name: 'PeerLink'),
      file: (line) => unawaited(_appendRaw(line)),
      enabled: (level) =>
          level != DiagnosticLevel.debug || _logLevel == AppLogLevel.verbose,
    );
  }

  /// Isolated file adapter for real filesystem fault/rotation tests only.
  AppFileLogger.forTesting(
    Directory root, {
    required DiagnosticSink console,
    IOSink Function(File)? sinkFactory,
  }) : _testRoot = root,
       _testSinkFactory = sinkFactory {
    diagnostics = DiagnosticLogger(
      console: console,
      file: (line) => unawaited(_appendRaw(line)),
      enabled: (_) => true,
    );
  }

  Directory? _testRoot;
  Directory? _sharedRoot;
  Directory? _sharedExportRoot;
  final IOSink Function(File)? _testSinkFactory;
  late final DiagnosticLogger diagnostics;
  static DiagnosticContext get context =>
      DiagnosticContext.current ?? instance.diagnostics.context();

  /// A new request at a long-lived timer boundary must not inherit the request
  /// that originally scheduled the timer. Preserve only the sink owner.
  static DiagnosticContext get newContext =>
      DiagnosticContext.current?.rootOperation() ??
      instance.diagnostics.context();

  static const String logLevelSettingsKey = 'app_log_level';
  static const int _maxLogFileBytes = 1024 * 1024;
  static const int _maxArchivedLogFiles = 5;
  static const Duration _flushInterval = Duration(milliseconds: 700);
  static AppLogLevel _logLevel = AppLogLevel.errorsOnly;
  static const List<String> _diagnosticPrefixes = <String>[
    '[chat_media]',
    '[relay_media]',
    '[invite]',
  ];

  static final AppFileLogger instance = AppFileLogger._();

  Directory? _logsDirectory;
  File? _logFile;
  IOSink? _sink;
  bool _initialized = false;
  Future<void>? _initializationFuture;
  Future<void> _writeQueue = Future<void>.value();
  Timer? _flushTimer;
  static const _maxPendingWrites = 256;
  int _pendingWrites = 0;
  int droppedWrites = 0;
  int failedWrites = 0;
  int _reportedDrops = 0;
  int _reportedFailures = 0;
  int deferredWrites = 0;
  int _reportedDeferrals = 0;
  int _fileWriteSuspensions = 0;

  /// Relocation has quiesced the canonical writer. Diagnostics must not reopen
  /// the private root while its encrypted manifest is copied/retired. The
  /// composition owner must drain existing writes before acquiring that lease.
  Future<T> withFileWritesSuspended<T>(Future<T> Function() action) async {
    _fileWriteSuspensions++;
    try {
      return await action();
    } finally {
      _fileWriteSuspensions--;
    }
  }

  /// Composition owns the OS lease; this sink must close before it is released.
  /// No private root is reopened while the shared root is unavailable.
  Future<void> bindSharedRoot(Directory root) async {
    await dispose();
    _sharedRoot = root;
    _sharedExportRoot = root;
  }

  Future<void> unbindSharedRoot(Directory root) async {
    if (_sharedRoot?.path != root.path) return;
    await dispose();
    _sharedRoot = null;
  }

  Future<void> _publishHealth() async {
    final drops = droppedWrites;
    final failures = failedWrites;
    final deferrals = deferredWrites;
    for (final entry in [
      (DiagnosticReason.queueFull, drops - _reportedDrops),
      (DiagnosticReason.writeFailure, failures - _reportedFailures),
      (DiagnosticReason.migrationDeferred, deferrals - _reportedDeferrals),
    ]) {
      if (entry.$2 == 0) continue;
      diagnostics.event(
        diagnostics.context(),
        DiagnosticEventCode.loggerHealth,
        DiagnosticComponent.runtime,
        DiagnosticStage.recovery,
        DiagnosticResult.deferred,
        reason: entry.$1,
        count: entry.$2,
        // Write on the existing serialized queue, without recursively enqueueing.
        healthWriter: (line) => _sink!.writeln(line),
      );
    }
    await _sink!.flush();
    _reportedDrops = drops;
    _reportedFailures = failures;
    _reportedDeferrals = deferrals;
  }

  static AppLogLevel get currentLevel => _logLevel;

  static AppLogLevel parseStoredLevel(Object? raw) {
    final value = raw?.toString().trim().toLowerCase();
    return switch (value) {
      'errors' || 'errors_only' || 'errorsonly' => AppLogLevel.errorsOnly,
      'verbose' => AppLogLevel.verbose,
      _ => AppLogLevel.verbose,
    };
  }

  static String storageValueFor(AppLogLevel level) {
    return switch (level) {
      AppLogLevel.errorsOnly => 'errors_only',
      AppLogLevel.verbose => 'verbose',
    };
  }

  static Future<void> configureFromStorage(StorageService storage) async {
    final settings = storage.getSettings();
    _logLevel = parseStoredLevel(settings.get(logLevelSettingsKey));
  }

  static Future<void> setLogLevel(
    AppLogLevel level, {
    StorageService? storage,
    bool persist = true,
  }) async {
    _logLevel = level;
    if (!persist || storage == null) {
      return;
    }
    await storage.getSettings().put(
      logLevelSettingsKey,
      storageValueFor(level),
    );
  }

  Future<void> initialize() async {
    if (_initialized) {
      return;
    }
    final current = _initializationFuture;
    if (current != null) {
      await current;
      return;
    }
    _initializationFuture = () async {
      final root = await _resolveRootDirectory();
      final logsDirectory = Directory('${root.path}/logs');
      await logsDirectory.create(recursive: true);
      _logsDirectory = logsDirectory;
      await _cleanupLegacyLogs(logsDirectory);
      _logFile = File('${logsDirectory.path}/app-v2.log');
      if (!await _logFile!.exists()) {
        await _logFile!.create(recursive: true);
      }
      await cleanupRetiredLogs(root);
      await _rotateIfNeeded(pruneArchives: true);
      // Rotation may already have opened the replacement writer.
      if (_sink == null) _openSink();
      _initialized = true;
    }();
    try {
      await _initializationFuture;
    } finally {
      // Root/protection unavailability must allow a later retry, never a
      // fallback to a different unprotected directory.
      _initializationFuture = null;
    }
  }

  static bool shouldLog(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    int? level,
    bool diagnostic = false,
  }) {
    if (diagnostic ||
        _diagnosticPrefixes.any((prefix) => message.startsWith(prefix))) {
      return true;
    }
    if (_logLevel == AppLogLevel.verbose) {
      return true;
    }
    if (error != null || stackTrace != null) {
      return true;
    }
    if (level != null && level >= 900) {
      return true;
    }
    return false;
  }

  static void log(
    String message, {
    String name = 'App',
    int? level,
    Object? error,
    StackTrace? stackTrace,
    bool diagnostic = false,
  }) {
    if (!shouldLog(
      message,
      error: error,
      stackTrace: stackTrace,
      level: level,
      diagnostic: diagnostic,
    )) {
      return;
    }
    (DiagnosticContext.current?.logger ?? instance.diagnostics).legacy(
      message,
      failure: error != null || stackTrace != null,
      level: level != null && level >= 1000
          ? DiagnosticLevel.error
          : level != null && level >= 900
          ? DiagnosticLevel.warn
          : error != null || stackTrace != null
          ? DiagnosticLevel.error
          : level != null && level < 800
          ? DiagnosticLevel.debug
          : DiagnosticLevel.info,
    );
  }

  static void raw(String message, {String name = 'raw'}) {}

  Future<String?> getLogFilePath() async {
    await flush();
    if (_sharedRoot == null && _sharedExportRoot != null) {
      return (await _existingSharedLog())?.path;
    }
    await initialize();
    return _logFile?.path;
  }

  /// Share existing protected files, including retained pre-startup NSE events.
  /// No copying, deletion, new directory or plaintext fallback is permitted.
  Future<List<String>> exportLogFilePaths() async {
    final context = DiagnosticContext.current ?? diagnostics.context();
    void event(
      DiagnosticResult result, [
      DiagnosticReason reason = DiagnosticReason.none,
    ]) => context.event(
      DiagnosticEventCode.storageAdmission,
      DiagnosticComponent.storage,
      DiagnosticStage.read,
      result,
      reason: reason,
      checkpoint: DiagnosticCheckpoint.diagnosticExport,
    );
    event(DiagnosticResult.start);
    try {
      final path = await getLogFilePath();
      if (path == null) {
        event(DiagnosticResult.deferred, DiagnosticReason.storageUnavailable);
        await flush();
        return const [];
      }
      await _existingExportPaths(File(path).parent);
      event(DiagnosticResult.success);
      await flush();
      // Our diagnostic writes may rotate the current file. Resolve after flush.
      return await _existingExportPaths(File(path).parent);
    } catch (error) {
      event(DiagnosticResult.failed, classifyDiagnosticError(error));
      await flush();
      rethrow;
    }
  }

  Future<List<String>> _existingExportPaths(Directory directory) async {
    final canonical = await directory.resolveSymbolicLinks();
    final separator = Platform.pathSeparator;
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        canonical !=
            '${await directory.parent.resolveSymbolicLinks()}${separator}logs') {
      throw StateError('Unsafe shared storage entry');
    }
    final files = <File>[];
    var entries = 0;
    await for (final entry in directory.list(followLinks: false)) {
      if (++entries > 64) {
        throw StateError('Diagnostic export limit exceeded');
      }
      final name = entry.uri.pathSegments.last;
      if (name != 'app-v2.log' &&
          !RegExp(r'^app-v2_\d+\.log$').hasMatch(name)) {
        continue;
      }
      if (await FileSystemEntity.type(entry.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await entry.resolveSymbolicLinks() != '$canonical$separator$name') {
        throw StateError('Unsafe shared storage entry');
      }
      final file = File(entry.path);
      if (await file.length() > _maxLogFileBytes * 2) {
        throw StateError('Diagnostic export limit exceeded');
      }
      files.add(file);
    }
    final archived =
        files
            .where((file) => file.uri.pathSegments.last != 'app-v2.log')
            .toList()
          ..sort((a, b) => b.path.compareTo(a.path));
    return List.unmodifiable([
      ...archived
          .take(_maxArchivedLogFiles)
          .toList()
          .reversed
          .map((file) => file.path),
      ...files
          .where((file) => file.uri.pathSegments.last == 'app-v2.log')
          .map((file) => file.path),
    ]);
  }

  /// Share named snapshots of the admitted files. Desktop share pickers may
  /// return as soon as the recipient is chosen, before it opens the files.
  Future<void> shareLogFiles(
    String peerId,
    Future<bool> Function(List<String> paths) share,
  ) async {
    final context = DiagnosticContext.current ?? diagnostics.context();
    final paths = await context.run(exportLogFilePaths);
    if (paths.isEmpty) return;
    final now = DateTime.now();
    final prefix =
        RegExp(r'^[A-Za-z0-9_-]{5}').stringMatch(peerId) ?? 'unknown';
    final timestamp = now
        .toIso8601String()
        .substring(0, 19)
        .replaceAll('T', '_')
        .replaceAll(':', '-');
    Directory? batch;
    var keepForRecipient = false;
    try {
      final snapshots = await context.trace(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.persist,
        () async {
          final base = await _prepareExportCache(now);
          final directory = await base.createTemp('batch-');
          batch = directory;
          final files = <String>[];
          for (final path in paths) {
            final source = File(path);
            final suffix = source.uri.pathSegments.last == 'app-v2.log'
                ? ''
                : '_archive-${files.length + 1}';
            final copy = await source.copy(
              '${directory.path}/${prefix}_$timestamp$suffix.log',
            );
            files.add(copy.path);
          }
          return files;
        },
        checkpoint: DiagnosticCheckpoint.diagnosticExport,
      );
      final shared = await context.trace(
        DiagnosticEventCode.storageAdmission,
        DiagnosticComponent.storage,
        DiagnosticStage.dispatch,
        () => share(snapshots),
        outcome: (sent) =>
            sent ? DiagnosticResult.success : DiagnosticResult.cancelled,
        reason: (sent) =>
            sent ? DiagnosticReason.none : DiagnosticReason.cancelled,
        checkpoint: DiagnosticCheckpoint.diagnosticExport,
      );
      keepForRecipient = shared && (Platform.isMacOS || Platform.isWindows);
    } finally {
      final directory = batch;
      if (directory != null && !keepForRecipient && await directory.exists()) {
        await context.trace(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.cleanup,
          () => directory.delete(recursive: true),
          checkpoint: DiagnosticCheckpoint.diagnosticExport,
        );
      }
    }
  }

  Future<Directory> _exportCacheDirectory() async {
    final parent =
        _testRoot ??
        (Platform.isIOS
            ? Directory.systemTemp
            : await getApplicationCacheDirectory());
    return Directory(
      '${await parent.resolveSymbolicLinks()}${Platform.pathSeparator}peerlink-log-export-v1',
    );
  }

  Future<Directory> _prepareExportCache(DateTime now) async {
    final base = await _exportCacheDirectory();
    await StorageFilesystemProtection.prepareTemporary(base);
    await base.create();
    if (await base.resolveSymbolicLinks() != base.path) {
      throw StateError('Unsafe shared storage entry');
    }
    var recent = 0;
    await for (final entry in base.list(followLinks: false)) {
      if (entry is! Directory ||
          !entry.path.split(Platform.pathSeparator).last.startsWith('batch-')) {
        continue;
      }
      if (now.difference((await entry.stat()).modified) >
          const Duration(days: 1)) {
        await entry.delete(recursive: true);
      } else if (++recent >= 32) {
        throw StateError('Diagnostic export limit exceeded');
      }
    }
    return base;
  }

  Future<String> readLog() async {
    await flush();
    if (_sharedRoot == null && _sharedExportRoot != null) {
      final file = await _existingSharedLog();
      return file == null ? '' : file.readAsString();
    }
    await initialize();
    final file = _logFile;
    if (file == null || !await file.exists()) {
      return '';
    }
    return file.readAsString();
  }

  /// Read-only export after preparation failure/disposal. Logs are outside the
  /// canonical relocation manifest; this never creates storage or opens DB/keys.
  Future<File?> _existingSharedLog() async {
    final root = _sharedExportRoot!;
    final file = File('${root.path}/logs/app-v2.log');
    if (!await file.exists()) return null;
    if (await root.resolveSymbolicLinks() != root.absolute.path ||
        await file.resolveSymbolicLinks() != file.absolute.path) {
      throw StateError('Shared diagnostic export unavailable');
    }
    return file;
  }

  Future<void> clear() async {
    _writeQueue = _writeQueue.then((_) async {
      await initialize();
      _flushTimer?.cancel();
      _flushTimer = null;
      await _sink?.flush();
      await _sink?.close();
      final file = _logFile;
      if (file != null) {
        await file.writeAsString('');
        _openSink();
      }
    });
    await _writeQueue;
  }

  Future<void> clearAll() async {
    _writeQueue = _writeQueue.then((_) async {
      await initialize();
      final logsDirectory = _logsDirectory;
      if (logsDirectory == null) {
        return;
      }

      _flushTimer?.cancel();
      _flushTimer = null;
      await _sink?.flush();
      await _sink?.close();
      _sink = null;

      if (await logsDirectory.exists()) {
        await for (final entity in logsDirectory.list(followLinks: false)) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      } else {
        await logsDirectory.create(recursive: true);
      }

      _logFile = File('${logsDirectory.path}/app-v2.log');
      if (!await _logFile!.exists()) {
        await _logFile!.create(recursive: true);
      }
      _openSink();
    });
    await _writeQueue;
    final exports = await _exportCacheDirectory();
    if (await exports.exists() &&
        await exports.resolveSymbolicLinks() == exports.path) {
      await exports.delete(recursive: true);
    }
  }

  Future<void> _appendRaw(String line) async {
    if (_sharedRoot == null &&
        (_fileWriteSuspensions > 0 || _sharedExportRoot != null)) {
      // No private-root recreation and no unprotected fallback during relocation.
      deferredWrites++;
      return;
    }
    if (_pendingWrites >= _maxPendingWrites) {
      droppedWrites++;
      return;
    }
    _pendingWrites++;
    _writeQueue = _recoverWriteQueue().then((_) async {
      try {
        await initialize();
        await _rotateIfNeeded();
        final sink = _sink;
        if (sink == null) throw StateError('Diagnostic sink unavailable');
        sink.writeln(line);
        if (droppedWrites != _reportedDrops ||
            failedWrites != _reportedFailures ||
            deferredWrites != _reportedDeferrals) {
          await _publishHealth();
        }
        _scheduleFlush();
      } catch (_) {
        failedWrites++;
      } finally {
        _pendingWrites--;
      }
    });
    await _writeQueue;
  }

  Future<void> _recoverWriteQueue() => _writeQueue.catchError((
    Object error,
    StackTrace stack,
  ) {
    // An explicitly awaited maintenance operation may fail. It must not poison
    // future best-effort appends or surface as an unhandled logging future.
    failedWrites++;
  });

  void _openSink() {
    final sink =
        _testSinkFactory?.call(_logFile!) ??
        _logFile!.openWrite(mode: FileMode.append);
    _sink = sink;
    unawaited(
      sink.done.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          failedWrites++;
          if (identical(_sink, sink)) {
            _sink = null;
            _initialized = false;
          }
        },
      ),
    );
    // Attach the file consumer before the next await. IOSink.done alone does
    // not observe the asynchronous open failure until a stream is attached.
    sink.add(const <int>[]);
  }

  Future<void> flush() => _flushSink();

  /// Drains and closes this writer on its queue. A later append can reopen it;
  /// it cannot race a close outside the queue and lose an accepted record.
  Future<void> dispose() {
    _writeQueue = _recoverWriteQueue().then((_) async {
      try {
        await _initializationFuture;
        _flushTimer?.cancel();
        _flushTimer = null;
        final sink = _sink;
        try {
          await sink?.flush();
        } finally {
          await sink?.close();
        }
      } catch (_) {
        failedWrites++;
      } finally {
        _sink = null;
        _initialized = false;
      }
    });
    return _writeQueue;
  }

  void _scheduleFlush() {
    if (_flushTimer?.isActive ?? false) {
      return;
    }
    _flushTimer = Timer(_flushInterval, () {
      _flushTimer = null;
      unawaited(_flushSink());
    });
  }

  Future<void> _flushSink() async {
    _writeQueue = _recoverWriteQueue().then((_) async {
      // Cancel inside the barrier: earlier queued appends may schedule a timer
      // after flush() is called but before this callback reaches the sink.
      _flushTimer?.cancel();
      _flushTimer = null;
      final sink = _sink;
      try {
        await sink?.flush();
      } catch (_) {
        failedWrites++;
        if (identical(_sink, sink)) {
          _sink = null;
          _initialized = false;
        }
        try {
          await sink?.close();
        } catch (_) {
          failedWrites++;
        }
      }
    });
    await _writeQueue;
  }

  Future<void> _rotateIfNeeded({bool pruneArchives = false}) async {
    final file = _logFile;
    final logsDirectory = _logsDirectory;
    if (file == null || logsDirectory == null) {
      return;
    }

    if (!await file.exists()) {
      await file.create(recursive: true);
    }

    final currentSize = await file.length();
    if (currentSize >= _maxLogFileBytes) {
      pruneArchives = true;
      _flushTimer?.cancel();
      _flushTimer = null;
      await _sink?.flush();
      await _sink?.close();
      _sink = null;

      final rotatedName = 'app-v2_${DateTime.now().millisecondsSinceEpoch}.log';
      final rotatedFile = File('${logsDirectory.path}/$rotatedName');
      await file.rename(rotatedFile.path);
      _logFile = File('${logsDirectory.path}/app-v2.log');
      await _logFile!.create(recursive: true);
      _openSink();
    }

    // Do not scan all archives for every diagnostic line. Initialization
    // and actual rotation are the only paths that need retention cleanup.
    if (!pruneArchives) return;
    final archived =
        logsDirectory
            .listSync(followLinks: false)
            .whereType<File>()
            .where((entry) {
              final name = entry.uri.pathSegments.isEmpty
                  ? entry.path
                  : entry.uri.pathSegments.last;
              return RegExp(r'^app-v2_\d+\.log$').hasMatch(name);
            })
            .toList(growable: false)
          ..sort((a, b) => b.path.compareTo(a.path));

    if (archived.length <= _maxArchivedLogFiles) {
      return;
    }

    for (final file in archived.skip(_maxArchivedLogFiles)) {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  /// Best-effort disposal of retired diagnostic files, outside storage readiness.
  /// Never follows links, removes directories recursively, or touches live logs.
  static Future<void> cleanupRetiredLogs(Directory root) async {
    final Directory canonicalRoot;
    try {
      canonicalRoot = Directory(await root.resolveSymbolicLinks());
    } on FileSystemException {
      developer.log(
        'Retired diagnostic cleanup deferred',
        name: 'AppFileLogger',
      );
      return;
    }
    for (final historical in StorageServicePaths.historicalStorageRoots(
      canonicalRoot,
    )) {
      if (historical.path == root.path) continue;
      final logs = Directory('${historical.path}/logs');
      await _cleanupLegacyLogs(logs);
    }
  }

  // Legacy diagnostics are disposable, never user-history/media evidence.
  // Unknown files and version-2 diagnostics remain untouched.
  static Future<void> _cleanupLegacyLogs(Directory logs) async {
    try {
      var parent = logs;
      var regular = true;
      while (parent.path != parent.parent.path) {
        if (await FileSystemEntity.type(parent.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          regular = false;
          break;
        }
        parent = parent.parent;
      }
      if (!regular) return;
      var count = 0;
      await for (final entry in logs.list(followLinks: false)) {
        if (++count > 1000) break;
        final name = entry.path.substring(logs.path.length + 1);
        if (entry is File && RegExp(r'^app(?:_\d+)?\.log$').hasMatch(name)) {
          await entry.delete();
        }
      }
    } on FileSystemException {
      developer.log(
        'Retired diagnostic cleanup deferred',
        name: 'AppFileLogger',
      );
    }
  }

  Future<Directory> _resolveRootDirectory() async {
    // Logging never initiates domain migration or chooses a tmp/cache fallback.
    if (_sharedRoot != null) return _sharedRoot!;
    if (_testRoot == null &&
        Platform.isIOS &&
        const bool.fromEnvironment('PEERLINK_PRODUCTION_SHARED_STORAGE')) {
      throw StateError('Shared diagnostic root not admitted');
    }
    return _testRoot ??
        await StorageServicePaths.resolveRootDirectory(foreground: false);
  }
}
