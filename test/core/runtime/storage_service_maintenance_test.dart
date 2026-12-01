import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/runtime/storage_service.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'confirmed platform maintenance marker is promoted without rerunning legacy work',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'peerlink.storage_maintenance.version': '1',
      });
      final root = await Directory.systemTemp.createTemp(
        'peerlink-maintenance-marker-',
      );
      final metrics = StorageMaintenanceMetrics();
      final storage = StorageService(
        maintenanceMetrics: metrics,
        rootDirectoryResolver: () => Future.value(root),
      );
      try {
        await storage.init();
        expect(metrics.legacyMigrationRuns, 0);
        expect(metrics.groupMigrationRuns, 0);
        expect(metrics.summaryRepairRuns, 0);
        expect(metrics.mediaPruneRuns, 0);
        expect(
          await File(
            '${root.path}/secure_storage/peerlink.storage_maintenance.version.json',
          ).exists(),
          isFalse,
        );
      } finally {
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'confirmed maintenance version skips migrations, repair and media pruning',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'peerlink-storage-maintenance-',
      );
      final firstMetrics = StorageMaintenanceMetrics();
      final first = StorageService(maintenanceMetrics: firstMetrics);

      try {
        await first.initForTesting(
          rootDirectory: root,
          runFullMaintenance: true,
        );
        expect(firstMetrics.legacyMigrationRuns, 1);
        expect(firstMetrics.groupMigrationRuns, 1);
        expect(firstMetrics.summaryRepairRuns, 1);
        expect(firstMetrics.mediaPruneRuns, 1);

        await StorageService.resetForTesting();
        final repeatMetrics = StorageMaintenanceMetrics();
        final repeat = StorageService(maintenanceMetrics: repeatMetrics);
        await repeat.initForTesting(
          rootDirectory: root,
          runFullMaintenance: true,
        );

        expect(repeatMetrics.legacyMigrationRuns, 0);
        expect(repeatMetrics.groupMigrationRuns, 0);
        expect(repeatMetrics.summaryRepairRuns, 0);
        expect(repeatMetrics.mediaPruneRuns, 0);
      } finally {
        await StorageService.resetForTesting();
        await root.delete(recursive: true);
      }
    },
  );
}
