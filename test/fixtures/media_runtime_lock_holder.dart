// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  final marker = File(args.single);
  await marker.writeAsString(
    jsonEncode({'version': 1, 'pid': pid}),
    flush: true,
  );
  final handle = await marker.open(mode: FileMode.append);
  try {
    await handle.lock(FileLock.exclusive);
    await marker.setLastModified(
      DateTime.now().subtract(const Duration(hours: 1)),
    );
    stdout.writeln('locked');
    await stdin.drain<void>();
  } finally {
    await handle.close();
  }
}
