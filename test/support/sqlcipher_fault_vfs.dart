// SPDX-License-Identifier: MPL-2.0
import 'dart:ffi';
import 'dart:io';
import 'dart:convert';
import 'package:sqlite3/unstable/ffi_bindings.dart' as native;

/// Native forwarding VFS, compiled only by tests into a disposable directory.
/// No application import, build hook, global fault flag or SQLite replacement.
class SqlcipherFaultVfs {
  SqlcipherFaultVfs._(this.library, this.context);
  final DynamicLibrary library;
  final Pointer<Void> context;

  static String get _libraryName =>
      Platform.isMacOS ? 'fault.dylib' : 'fault.so';

  static Future<Directory> compile({
    String? compiler,
    Directory? temporaryDirectory,
  }) async {
    if (!Platform.isMacOS && !Platform.isLinux) {
      throw UnsupportedError('Fault VFS requires a macOS or Linux host');
    }
    final root = await (temporaryDirectory ?? Directory.systemTemp).createTemp(
      'peerlink-vfs-code-',
    );
    try {
      final executable =
          compiler ??
          (Platform.isMacOS ? 'xcrun' : Platform.environment['CC'] ?? 'cc');
      final arguments = [
        if (Platform.isMacOS && compiler == null) 'clang',
        '-std=c11',
        '-Wall',
        '-Wextra',
        '-Werror',
        if (Platform.isMacOS) '-dynamiclib',
        if (Platform.isLinux) ...['-shared', '-fPIC', '-D_GNU_SOURCE'],
        'test/native/sqlcipher_fault_vfs.c',
        '-o',
        '${root.path}/$_libraryName',
        if (Platform.isLinux) '-ldl',
      ];
      final result = await Process.run(executable, arguments);
      if (result.exitCode != 0) {
        throw ProcessException(
          executable,
          arguments,
          'Test VFS compiler failed: ${result.stderr}',
          result.exitCode,
        );
      }
      return root;
    } catch (_) {
      await root.delete(recursive: true);
      rethrow;
    }
  }

  factory SqlcipherFaultVfs.install(Directory code, String databasePath) {
    final library = DynamicLibrary.open('${code.path}/$_libraryName');
    final encoded = utf8.encode(databasePath);
    final path = library
        .lookupFunction<
          Pointer<Uint8> Function(Int),
          Pointer<Uint8> Function(int)
        >('peerlink_fault_alloc')(encoded.length + 1);
    if (path == nullptr) throw StateError('Test path allocation failed');
    path.asTypedList(encoded.length).setAll(0, encoded);
    try {
      final context = library
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>),
            Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>)
          >(
            'peerlink_fault_create',
          )(native.addresses.sqlite3_vfs_register.cast(), path);
      if (context == nullptr) throw StateError('Test VFS registration failed');
      return SqlcipherFaultVfs._(library, context);
    } finally {
      library.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('peerlink_fault_free')(path.cast());
    }
  }

  // kind: main=1, WAL=2, rollback journal=3.
  // method: open=1, write=2, sync=3, truncate=4.
  void arm({
    required int kind,
    required int method,
    required int code,
    int skip = 0,
  }) =>
      library.lookupFunction<
        Void Function(Pointer<Void>, Int, Int, Int, Int),
        void Function(Pointer<Void>, int, int, int, int)
      >('peerlink_fault_arm')(context, kind, method, code, skip);

  int get hits => library
      .lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'peerlink_fault_hits',
      )(context);
  void disarm() =>
      library.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('peerlink_fault_disarm')(context);
  void dispose() =>
      library.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('peerlink_fault_destroy')(context);
}
