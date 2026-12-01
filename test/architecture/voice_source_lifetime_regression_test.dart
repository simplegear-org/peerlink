import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('outbound file path is committed before enqueueing', () {
    final source = File(
      'lib/features/chat/application/chat_file_send_coordinator.dart',
    ).readAsStringSync();
    final durable = source.indexOf(
      'if (commitBeforeEnqueue || (filePath != null && filePath.isNotEmpty))',
    );
    final queue = source.indexOf('_fileTransferCoordinator.enqueue(', durable);
    expect(durable, greaterThan(0));
    expect(queue, greaterThan(durable));
    expect(source, contains('if (fileBytes != null) {'));
  });
}
