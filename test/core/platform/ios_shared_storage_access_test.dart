// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/core/platform/ios_shared_storage_access.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String? held;
  late bool ready, locked, lostReply;
  late String path;
  late List<String> releasedTokens;
  Future<Object?> invoke(String method, Map<String, Object> args) async {
    final token = args['token'] as String;
    if (method == 'acquire') {
      if (held != null) throw PlatformException(code: 'busy');
      held = token;
      if (lostReply) throw TimeoutException('synthetic');
      return {'root': path, 'ready': ready, 'protection': 'class_c'};
    }
    if (method == 'release') {
      releasedTokens.add(token);
      if (held == token) held = null;
      return true;
    }
    if (held != token || locked) {
      throw PlatformException(code: 'protected_unavailable');
    }
    if (method == 'read') return 'synthetic';
    return true;
  }

  setUp(() async {
    root = Directory(
      (await Directory.systemTemp.createTemp(
        'ios-shared-port-',
      )).resolveSymbolicLinksSync(),
    );
    path = root.path;
    held = null;
    ready = true;
    locked = false;
    lostReply = false;
    releasedTokens = [];
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'existing EX requires ready root and passes only a build-owned flag',
    () async {
      final calls = <Map<String, Object>>[];
      final access = IosSharedStorageAccess(
        existingExclusive: true,
        invoke: (method, args) async {
          if (method == 'acquire') calls.add(Map.of(args));
          return invoke(method, args);
        },
      );
      await expectLater(
        access.acquire(requireReady: false),
        throwsArgumentError,
      );
      expect(calls, isEmpty);
      final lease = await access.acquire(requireReady: true);
      expect(calls.single['existingExclusive'], true);
      expect(calls.single['requireReady'], true);
      await lease.release();
      expect(held, isNull);
      ready = false;
      await expectLater(
        access.acquire(requireReady: true),
        throwsA(isA<SharedStoragePlatformException>()),
      );
      expect(held, isNull);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test(
    'malformed replies fail closed even when diagnostic storage fails',
    () async {
      final context = DiagnosticLogger(
        console: (_) {},
        file: (_) => throw StateError('private-path-canary'),
        enabled: (_) => true,
      ).context();
      for (final reply in <Object?>[
        null,
        'private-path-canary',
        {'root': root.path, 'ready': true},
        {'root': root.path, 'ready': 'true', 'protection': 'class_c'},
        {'root': root.path, 'ready': true, 'protection': 'unknown'},
        {
          'root': root.path,
          'ready': true,
          'protection': 'class_c',
          'extra': 'canary',
        },
      ]) {
        var released = 0;
        final access = IosSharedStorageAccess(
          diagnostic: context,
          invoke: (method, args) async {
            if (method == 'release') {
              released++;
              return true;
            }
            return reply;
          },
        );
        await expectLater(
          access.acquire(requireReady: false),
          throwsA(
            isA<SharedStoragePlatformException>()
                .having(
                  (e) => e.diagnosticReason,
                  'reason',
                  DiagnosticReason.nativeReplyInvalid,
                )
                .having(
                  (e) => e.diagnosticDetails!.eventCode,
                  'event',
                  DiagnosticEventCode.storageRoot,
                )
                .having(
                  (e) => e.diagnosticDetails!.supportText,
                  'safe UI',
                  isNot(contains('canary')),
                ),
          ),
        );
        expect(released, 1);
        expect(await root.list().toList(), isEmpty);
      }
    },
  );

  for (final scenario in [
    'relative',
    'trailing',
    'dot',
    'link',
    'escape',
    'intermediate',
    'file',
    'missing',
    'reply',
    'readiness',
  ]) {
    test(
      'post-reply $scenario is classified at root and releases its lease',
      () async {
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: (_) {},
          file: lines.add,
          enabled: (_) => true,
        ).context();
        Object? reply;
        var reason = DiagnosticReason.invalidCanonicalRoot;
        switch (scenario) {
          case 'relative':
            path = 'private/path-canary';
            reason = DiagnosticReason.rootRelativePath;
          case 'trailing':
            path = '${root.path}/';
          case 'dot':
            path =
                '${root.path}/../${root.uri.pathSegments.where((s) => s.isNotEmpty).last}';
          case 'link':
            await Directory('${root.path}/target').create();
            path = (await Link(
              '${root.path}/link',
            ).create('${root.path}/target')).path;
            reason = DiagnosticReason.rootSymlinkEscape;
          case 'escape':
            path = (await Link(
              '${root.path}/escape',
            ).create(root.parent.path)).path;
            reason = DiagnosticReason.rootSymlinkEscape;
          case 'intermediate':
            await Directory(
              '${root.path}/target/child',
            ).create(recursive: true);
            await Link('${root.path}/alias').create('${root.path}/target');
            path = '${root.path}/alias/child';
            reason = DiagnosticReason.rootSymlinkEscape;
          case 'file':
            path = (await File(
              '${root.path}/file',
            ).writeAsString('private-canary')).path;
            reason = DiagnosticReason.rootTypeInvalid;
          case 'missing':
            path = '${root.path}/absent';
            reason = DiagnosticReason.rootMissing;
          case 'reply':
            reply = {
              'root': ['private-canary'],
              'ready': true,
            };
            reason = DiagnosticReason.nativeReplyInvalid;
          case 'readiness':
            ready = false;
            reason = DiagnosticReason.nativeReadinessMissing;
        }
        final access = IosSharedStorageAccess(
          diagnostic: context,
          invoke: (method, args) async {
            final result = await invoke(method, args);
            return method == 'acquire' && reply != null ? reply : result;
          },
        );
        try {
          await context.trace(
            DiagnosticEventCode.storageAdmission,
            DiagnosticComponent.storage,
            DiagnosticStage.admission,
            () => access.acquire(requireReady: true),
            captureFailure: true,
          );
          fail('Expected denial');
        } on SharedStoragePlatformException catch (error) {
          final details = error.diagnosticDetails!;
          expect(details.eventCode, DiagnosticEventCode.storageRoot);
          expect(details.stage, DiagnosticStage.root);
          expect(details.reason, reason);
          expect(details.operationId, context.operationId);
          expect(details.supportText, isNot(contains('canary')));
          expect(details.supportText, isNot(contains(root.path)));
        }
        final events = lines.map((line) => jsonDecode(line) as Map).toList();
        final failure = events.singleWhere(
          (e) => e['event_code'] == 'STORAGE_ROOT' && e['result'] == 'failed',
        );
        expect(failure['stage'], 'root');
        expect(failure['operation_id'], context.operationId);
        expect(failure['run_id'], isNotEmpty);
        expect(failure['process_role'], 'runner');
        expect(
          events.where(
            (e) =>
                e['event_code'] == 'STORAGE_ROOT' && e['result'] == 'success',
          ),
          isEmpty,
        );
        expect(lines.join(), isNot(contains(root.path)));
        expect(lines.join(), isNot(contains('canary')));
        expect(held, isNull);
        expect(releasedTokens, hasLength(1));
        // Same adapter can acquire again after a validation failure.
        path = root.path;
        ready = true;
        reply = null;
        await (await access.acquire(requireReady: true)).release();
      },
    );
  }

  test(
    'native protection denial has a correlated classified event without payload',
    () async {
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: lines.add,
        file: (_) {},
        enabled: (_) => true,
      ).context();
      final access = IosSharedStorageAccess(
        diagnostic: context,
        invoke: (method, args) async {
          if (method == 'release') return true;
          throw PlatformException(
            code: 'shared_storage_unavailable',
            message: 'secret/key/path',
            details: {
              'stage': 'protection',
              'reason_code': 'protection_attribute_missing',
            },
          );
        },
      );
      await expectLater(
        access.acquire(requireReady: false),
        throwsA(
          isA<SharedStoragePlatformException>().having(
            (e) => classifyDiagnosticError(e),
            'reason',
            DiagnosticReason.protectionAttributeMissing,
          ),
        ),
      );
      final events = lines.map((line) => jsonDecode(line) as Map).toList();
      final failure = events.singleWhere(
        (e) => e['event_code'] == 'STORAGE_ROOT' && e['result'] == 'failed',
      );
      expect(failure['stage'], 'integrity');
      expect(failure['reason_code'], 'protection_attribute_missing');
      expect(events.map((e) => e['operation_id']).toSet(), {
        context.operationId,
      });
      expect(lines.join(), isNot(contains('secret')));
    },
  );

  for (final entry in {
    'permission_denied': DiagnosticReason.permissionDenied,
    'root_missing': DiagnosticReason.rootMissing,
  }.entries) {
    test(
      'native root ${entry.key} preserves typed reason and correlation',
      () async {
        final lines = <String>[];
        final context = DiagnosticLogger(
          console: (_) {},
          file: lines.add,
          enabled: (_) => true,
        ).context();
        final access = IosSharedStorageAccess(
          diagnostic: context,
          invoke: (method, args) async {
            if (method == 'release') return true;
            throw PlatformException(
              code: 'shared_storage_unavailable',
              message: 'secret/path/key-canary',
              details: {'stage': 'root', 'reason_code': entry.key},
            );
          },
        );
        await expectLater(
          access.acquire(requireReady: false),
          throwsA(
            isA<SharedStoragePlatformException>()
                .having(
                  (error) => error.diagnosticReason,
                  'reason',
                  entry.value,
                )
                .having(
                  (error) => error.point,
                  'native point',
                  SharedStorageFailurePoint.root,
                ),
          ),
        );
        final event = lines
            .map((line) => jsonDecode(line) as Map)
            .singleWhere(
              (event) =>
                  event['event_code'] == 'STORAGE_ROOT' &&
                  event['result'] == 'failed',
            );
        expect(event['reason_code'], entry.key);
        expect(event['stage'], 'root');
        expect(event['operation_id'], context.operationId);
        expect(lines.join(), isNot(contains('canary')));
        expect(lines.join(), isNot(contains(root.path)));
      },
    );
  }

  test(
    'native reason survives the outer admission boundary for UI without a file',
    () async {
      final context = DiagnosticLogger(
        console: (_) {},
        file: (_) => throw StateError('private/path'),
        enabled: (_) => true,
      ).context();
      final access = IosSharedStorageAccess(
        diagnostic: context,
        invoke: (method, args) async {
          if (method == 'release') return true;
          throw PlatformException(
            code: 'shared_storage_unavailable',
            message: 'secret/identity/key-canary',
            details: {'stage': 'lease', 'reason_code': 'permission_denied'},
          );
        },
      );
      try {
        await context.trace(
          DiagnosticEventCode.storageAdmission,
          DiagnosticComponent.storage,
          DiagnosticStage.admission,
          () => access.acquire(requireReady: false),
          captureFailure: true,
        );
        fail('Expected denial');
      } on SharedStoragePlatformException catch (failure) {
        final detail = failure.diagnosticDetails!;
        expect(detail.reason, DiagnosticReason.permissionDenied);
        expect(detail.eventCode, DiagnosticEventCode.storageRoot);
        expect(detail.operationId, context.operationId);
        expect(detail.supportText, isNot(contains('canary')));
        expect(failure.message, isNull);
        expect(failure.details, isNull);
      }
    },
  );

  test(
    'bridge timeout is local, correlated and distinct from network timeout',
    () async {
      final lines = <String>[];
      final context = DiagnosticLogger(
        console: lines.add,
        file: (_) {},
        enabled: (_) => true,
      ).context();
      final access = IosSharedStorageAccess(
        diagnostic: context,
        invoke: (method, args) async {
          if (method == 'release') return true;
          throw TimeoutException('secret/path');
        },
      );
      try {
        await access.acquire(requireReady: false);
        fail('Expected timeout');
      } on SharedStorageTimeoutException catch (failure) {
        expect(failure.diagnosticReason, DiagnosticReason.nativeBridgeTimeout);
        expect(failure.diagnosticDetails.operationId, context.operationId);
        expect(failure.toString(), isNot(contains('secret')));
      }
      expect(lines.join(), contains('native_bridge_timeout'));
      expect(lines.join(), isNot(contains('network_timeout')));
    },
  );

  test('untrusted native details never become diagnostic fields', () {
    for (final details in [
      null,
      {'stage': 'secret/path', 'reason_code': 'key-canary'},
      {'stage': 'root', 'reason_code': 'storage_full', 'token': 'secret'},
      {'stage': [], 'reason_code': {}},
    ]) {
      final failure = SharedStoragePlatformException.decode(details);
      expect(failure.diagnosticReason, DiagnosticReason.storageUnavailable);
      expect(failure.message, isNull);
      expect(failure.details, isNull);
      expect(failure.toString(), isNot(contains('secret')));
    }
  });

  test(
    'keychain denial reaches the existing file export without secrets',
    () async {
      final owner = AppFileLogger.forTesting(root, console: (_) {});
      final context = owner.diagnostics.context();
      final access = IosSharedStorageAccess(
        diagnostic: context,
        invoke: (method, args) async {
          if (method == 'acquire') {
            return {'root': root.path, 'ready': true, 'protection': 'class_c'};
          }
          if (method == 'release') return true;
          throw PlatformException(
            code: 'shared_storage_unavailable',
            message: 'account-key-canary',
            details: {
              'stage': 'keychain',
              'reason_code': 'keychain_access_denied',
            },
          );
        },
      );
      try {
        final lease = await access.acquire(requireReady: true);
        await expectLater(
          lease.secrets.read('peerlink.secret-canary'),
          throwsA(
            isA<SharedStoragePlatformException>().having(
              (e) => e.diagnosticReason,
              'reason',
              DiagnosticReason.keychainAccessDenied,
            ),
          ),
        );
        await lease.release();
        final exported = await owner.readLog();
        expect(exported, contains('STORAGE_KEY'));
        expect(exported, contains('keychain_access_denied'));
        expect(exported, contains(context.operationId));
        expect(exported, isNot(contains('canary')));
        expect(exported, isNot(contains(root.path)));
      } finally {
        await owner.dispose();
      }
    },
  );

  test(
    'simulated native admission requires the explicit Debug Dart gate',
    () async {
      final access = IosSharedStorageAccess(
        invoke: (method, args) async {
          if (method == 'release') return true;
          return {'root': root.path, 'ready': true, 'protection': 'simulated'};
        },
      );
      if (const bool.fromEnvironment('PEERLINK_SIMULATOR_STORAGE_TEST')) {
        final lease = await access.acquire(requireReady: false);
        await lease.release();
      } else {
        await expectLater(
          access.acquire(requireReady: false),
          throwsA(
            isA<SharedStoragePlatformException>().having(
              (e) => e.diagnosticReason,
              'reason',
              DiagnosticReason.protectionAttributeMissing,
            ),
          ),
        );
      }
    },
  );

  test(
    'lease retains protected access until explicit release and is idempotent',
    () async {
      final access = IosSharedStorageAccess(invoke: invoke);
      final lease = await access.acquire(requireReady: true);
      expect(held, isNotNull);
      expect(await lease.secrets.read('peerlink.synthetic'), 'synthetic');
      await lease.release();
      await lease.release();
      expect(held, isNull);
      expect(releasedTokens, hasLength(1));
      await expectLater(
        lease.secrets.read('peerlink.synthetic'),
        throwsStateError,
      );
    },
  );
  test(
    'failed concurrent acquisition cannot release the first lease',
    () async {
      final access = IosSharedStorageAccess(invoke: invoke);
      final lease = await access.acquire(requireReady: true);
      final first = held;
      await expectLater(
        access.acquire(requireReady: true),
        throwsA(isA<PlatformException>()),
      );
      expect(held, first);
      expect(releasedTokens.single, isNot(first));
      await lease.release();
    },
  );
  test('lost acquire response releases only its owned request token', () async {
    lostReply = true;
    await expectLater(
      IosSharedStorageAccess(invoke: invoke).acquire(requireReady: true),
      throwsA(isA<TimeoutException>()),
    );
    expect(held, isNull);
    expect(releasedTokens, hasLength(1));
  });
  test(
    'readiness and path-link denial cannot expose the protected store',
    () async {
      ready = false;
      final access = IosSharedStorageAccess(invoke: invoke);
      await expectLater(
        access.acquire(requireReady: true),
        throwsA(isA<SharedStoragePlatformException>()),
      );
      expect(held, isNull);
      ready = true;
      final link = await Link('${root.path}/link').create(root.path);
      path = link.path;
      await expectLater(
        access.acquire(requireReady: true),
        throwsA(isA<SharedStoragePlatformException>()),
      );
      expect(held, isNull);
    },
  );
  test(
    'BFU/platform failure remains an error rather than missing key',
    () async {
      final lease = await IosSharedStorageAccess(
        invoke: invoke,
      ).acquire(requireReady: true);
      locked = true;
      await expectLater(
        lease.secrets.read('peerlink.synthetic'),
        throwsA(isA<PlatformException>()),
      );
      await lease.release();
    },
  );
  test('ordinary compilation never admits the private fixture API', () async {
    await expectLater(
      IosSharedStorageAccess(invoke: invoke).acquireFixture(),
      throwsStateError,
    );
    expect(held, isNull);
    expect(releasedTokens, isEmpty);
  });
}
