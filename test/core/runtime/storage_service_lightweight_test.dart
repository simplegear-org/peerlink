import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'lightweight startup restores file-backed runtime settings without maintenance',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-storage-lightweight-',
      );
      final foreground = StorageService(
        rootDirectoryResolver: () async => root,
      );

      try {
        await foreground.init();
        await foreground.getSettings().put('relay_servers', <String>[
          'https://relay.example',
        ]);
        await foreground.getSettings().put(
          'push_servers',
          <Map<String, dynamic>>[
            <String, dynamic>{'url': 'https://push.example', 'enabled': true},
          ],
        );
        await foreground.getSettings().put(
          'peer_relay_directory',
          <String, dynamic>{
            'peer-a': <String>['https://relay.example'],
          },
        );

        await StorageService.resetForTesting();
        final metrics = StorageMaintenanceMetrics();
        final headless = StorageService(
          maintenanceMetrics: metrics,
          rootDirectoryResolver: () async => root,
        );

        await headless.initLightweight();

        expect(headless.getSettings().get('relay_servers'), <String>[
          'https://relay.example',
        ]);
        expect(
          headless.getSettings().get('push_servers'),
          <Map<String, dynamic>>[
            <String, dynamic>{'url': 'https://push.example', 'enabled': true},
          ],
        );
        expect(
          headless.getSettings().get('peer_relay_directory'),
          <String, dynamic>{
            'peer-a': <String>['https://relay.example'],
          },
        );
        expect(metrics.legacyMigrationRuns, 0);
        expect(metrics.groupMigrationRuns, 0);
        expect(metrics.summaryRepairRuns, 0);
        expect(metrics.mediaPruneRuns, 0);
      } finally {
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );
}
