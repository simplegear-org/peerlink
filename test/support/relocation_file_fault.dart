// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A one-shot failure at a Dart file operation, never a checkpoint callback.
/// SQLCipher's native VFS does not pass through IOOverrides.
class RelocationFileFault {
  RelocationFileFault(this.matches, this.operation, {this.osCode = 28});

  final bool Function(String) matches;
  final String operation;
  final int osCode;
  int hits = 0;

  void check(String path, String current) {
    if (hits == 0 && matches(path) && operation == current) {
      hits++;
      throw FileSystemException(
        'Synthetic file operation failure',
        path,
        OSError('Synthetic fault', osCode),
      );
    }
  }

  Future<T> run<T>(Future<T> Function() action) {
    final realZone = Zone.current;
    return IOOverrides.runZoned(
      action,
      createFile: (path) {
        final file = realZone.run(() => File(path));
        return matches(path) ? _FaultFile(file, this) : file;
      },
    );
  }
}

class _FaultFile implements File {
  _FaultFile(this.file, this.fault);
  final File file;
  final RelocationFileFault fault;

  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      file.readAsString(encoding: encoding);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    fault.check(path, 'open');
    final handle = await file.open(mode: mode);
    return mode == FileMode.read ? handle : _FaultHandle(handle, fault, path);
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    fault.check(path, 'write');
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String newPath) async {
    fault.check(path, 'rename');
    return file.rename(newPath);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    fault.check(path, 'delete');
    return file.delete(recursive: recursive);
  }

  // Unexpected operations fail the test instead of silently bypassing faults.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FaultHandle implements RandomAccessFile {
  _FaultHandle(this.file, this.fault, this.path);
  final RandomAccessFile file;
  final RelocationFileFault fault;
  @override
  final String path;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    fault.check(path, 'write');
    await file.writeFrom(buffer, start, end);
    return this;
  }

  @override
  Future<RandomAccessFile> flush() async {
    fault.check(path, 'flush');
    await file.flush();
    return this;
  }

  @override
  Future<void> close() => file.close();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
