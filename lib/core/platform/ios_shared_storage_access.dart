// SPDX-License-Identifier: MPL-2.0
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../security/secret_store.dart';
import '../runtime/app_file_logger.dart';
import '../runtime/structured_diagnostic.dart';
import 'shared_storage_access.dart';

typedef SharedStorageInvoke =
    Future<Object?> Function(String method, Map<String, Object> args);

final class SharedStorageTimeoutException extends TimeoutException
    implements DiagnosticOperationFailure {
  SharedStorageTimeoutException(this.diagnosticDetails)
    : super('Shared storage bridge timeout');
  @override
  final DiagnosticFailureDetails diagnosticDetails;
  @override
  DiagnosticReason get diagnosticReason => diagnosticDetails.reason;
}

/// Closed native failure origin; UI diagnostic stages deliberately group some
/// origins, so admission decisions must retain this finer classification.
enum SharedStorageFailurePoint {
  configuration,
  container,
  lease,
  root,
  protection,
  readiness,
  keychain,
  release,
}

/// Sanitized native failure, preserving PlatformException compatibility.
final class SharedStoragePlatformException extends PlatformException
    implements DiagnosticOperationFailure {
  SharedStoragePlatformException._(
    this.diagnosticStage,
    this.diagnosticReason, {
    this.diagnosticDetails,
    this.point,
  }) : super(code: 'shared_storage_unavailable');

  final DiagnosticStage diagnosticStage;
  final SharedStorageFailurePoint? point;
  @override
  final DiagnosticReason diagnosticReason;
  @override
  final DiagnosticFailureDetails? diagnosticDetails;

  static SharedStoragePlatformException decode(Object? details) {
    const stages = {
      'configuration': DiagnosticStage.admission,
      'container': DiagnosticStage.root,
      'lease': DiagnosticStage.admission,
      'root': DiagnosticStage.root,
      'protection': DiagnosticStage.integrity,
      'readiness': DiagnosticStage.admission,
      'keychain': DiagnosticStage.keychain,
      'release': DiagnosticStage.cleanup,
    };
    const reasons = {
      'invalid_configuration': DiagnosticReason.invalidConfiguration,
      'app_group_unavailable': DiagnosticReason.appGroupUnavailable,
      'invalid_canonical_root': DiagnosticReason.invalidCanonicalRoot,
      'root_missing': DiagnosticReason.rootMissing,
      'lease_unavailable': DiagnosticReason.leaseUnavailable,
      'keychain_unavailable': DiagnosticReason.keychainUnavailable,
      'keychain_entitlement_missing':
          DiagnosticReason.keychainEntitlementMissing,
      'keychain_access_denied': DiagnosticReason.keychainAccessDenied,
      'migration_deferred': DiagnosticReason.migrationDeferred,
      'integrity_failure': DiagnosticReason.integrityFailure,
      'protection_attribute_missing':
          DiagnosticReason.protectionAttributeMissing,
      'protection_class_mismatch': DiagnosticReason.protectionClassMismatch,
      'protection_attribute_invalid':
          DiagnosticReason.protectionAttributeInvalid,
      'storage_full': DiagnosticReason.storageFull,
      'permission_denied': DiagnosticReason.permissionDenied,
      'storage_unavailable': DiagnosticReason.storageUnavailable,
    };
    if (details is! Map ||
        details.length != 2 ||
        details['stage'] is! String ||
        details['reason_code'] is! String) {
      return SharedStoragePlatformException._(
        DiagnosticStage.admission,
        DiagnosticReason.storageUnavailable,
      );
    }
    return SharedStoragePlatformException._(
      stages[details['stage']] ?? DiagnosticStage.admission,
      reasons[details['reason_code']] ?? DiagnosticReason.storageUnavailable,
      point: SharedStorageFailurePoint.values
          .where((point) => point.name == details['stage'])
          .firstOrNull,
    );
  }
}

/// A per-composition adapter, usable by a headless engine without a plugin
/// registry. The native owner resolves configuration/entitlements and paths.
class IosSharedStorageAccess implements SharedStorageAccess {
  IosSharedStorageAccess({
    SharedStorageInvoke? invoke,
    DiagnosticContext? diagnostic,
    this.existingExclusive = false,
  }) : _invoke = invoke ?? _platformInvoke,
       _diagnostic = diagnostic;
  final SharedStorageInvoke _invoke;
  final DiagnosticContext? _diagnostic;

  /// Admission-only EX on an existing ready root; never creates a root.
  final bool existingExclusive;
  _IosSharedHandle? _currentHandle;

  Future<Object?> _invokeNative(
    String method,
    Map<String, Object> args, {
    Future<void> Function(Object?)? validate,
  }) async {
    final context =
        DiagnosticContext.current ?? _diagnostic ?? AppFileLogger.context;
    final code = switch (method) {
      'acquire' => DiagnosticEventCode.storageRoot,
      'treeProtection' => DiagnosticEventCode.storageIntegrity,
      'release' => DiagnosticEventCode.storageAdmission,
      _ => DiagnosticEventCode.storageKey,
    };
    final stage = switch (method) {
      'acquire' => DiagnosticStage.root,
      'treeProtection' => DiagnosticStage.integrity,
      'release' => DiagnosticStage.cleanup,
      _ => DiagnosticStage.keychain,
    };
    context.event(
      code,
      DiagnosticComponent.storage,
      stage,
      DiagnosticResult.start,
    );
    try {
      final value = await _invoke(method, args);
      final simulated = method == 'acquire'
          ? value is Map && value['protection'] == 'simulated'
          : _currentHandle?.simulated == true;
      if (simulated &&
          !(kDebugMode &&
              const bool.fromEnvironment('PEERLINK_SIMULATOR_STORAGE_TEST'))) {
        throw SharedStoragePlatformException._(
          DiagnosticStage.integrity,
          DiagnosticReason.protectionAttributeMissing,
        );
      }
      await validate?.call(value);
      context.event(
        code,
        DiagnosticComponent.storage,
        stage,
        DiagnosticResult.success,
        reason: simulated
            ? DiagnosticReason.protectionSimulated
            : DiagnosticReason.none,
      );
      return value;
    } catch (error) {
      final failure =
          error is PlatformException &&
              error.code == 'shared_storage_unavailable' &&
              error is! SharedStoragePlatformException
          ? SharedStoragePlatformException.decode(error.details)
          : error;
      final reason = error is TimeoutException
          ? DiagnosticReason.nativeBridgeTimeout
          : error is MissingPluginException
          ? DiagnosticReason.nativeRuntimeUnavailable
          : classifyDiagnosticError(failure);
      context.event(
        code,
        DiagnosticComponent.storage,
        failure is SharedStoragePlatformException
            ? failure.diagnosticStage
            : stage,
        DiagnosticResult.failed,
        reason: reason,
      );
      final details = DiagnosticFailureDetails(
        context: context,
        eventCode: code,
        stage: failure is SharedStoragePlatformException
            ? failure.diagnosticStage
            : stage,
        reason: reason,
      );
      if (error is TimeoutException) {
        throw SharedStorageTimeoutException(details);
      }
      if (failure is PlatformException) {
        throw SharedStoragePlatformException._(
          details.stage,
          reason,
          diagnosticDetails: details,
          point: failure is SharedStoragePlatformException
              ? failure.point
              : null,
        );
      }
      throw DiagnosticException(details);
    }
  }

  /// Isolated Runner fixture only. Native derives its staging root and separate
  /// private Keychain SERVICE; production user's default items are never used.
  Future<({SharedStorageHandle lease, Directory source, SecretStore secrets})>
  acquireFixture() async {
    if (!const bool.fromEnvironment('NSE_SHARED_STORAGE_FIXTURE')) {
      throw StateError('Shared fixture disabled');
    }
    final lease = (await acquire(requireReady: false)) as _IosSharedHandle;
    try {
      final path = await lease._call('fixtureRoot', {});
      if (path is! String ||
          !Directory(path).isAbsolute ||
          await Directory(path).resolveSymbolicLinks() != path) {
        throw StateError('Shared fixture unavailable');
      }
      return (
        lease: lease,
        source: Directory(path),
        secrets: _FixtureSecrets(() {
          final active = _currentHandle;
          if (active == null) {
            throw StateError('Shared fixture lease unavailable');
          }
          return active;
        }),
      );
    } catch (_) {
      await lease.release();
      rethrow;
    }
  }

  static Future<Object?> _platformInvoke(
    String method,
    Map<String, Object> args,
  ) {
    const codec = StandardMethodCodec();
    final reply = Completer<Object?>();
    PlatformDispatcher.instance.sendPlatformMessage(
      'org.simplegear.peerlink/shared_storage',
      codec.encodeMethodCall(MethodCall(method, args)),
      (data) {
        try {
          if (data == null) {
            throw StateError('Shared storage bridge unavailable');
          }
          reply.complete(codec.decodeEnvelope(data));
        } catch (error, stack) {
          reply.completeError(error, stack);
        }
      },
    );
    return reply.future.timeout(const Duration(seconds: 5));
  }

  @override
  Future<SharedStorageHandle> acquire({required bool requireReady}) async {
    if (existingExclusive && !requireReady) {
      throw ArgumentError('Existing exclusive admission requires readiness');
    }
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    try {
      final result = await _invokeNative('acquire', {
        'token': token,
        'requireReady': requireReady,
        if (existingExclusive) 'existingExclusive': true,
      }, validate: (value) => _validateRootReply(value, requireReady));
      final reply = result as Map;
      final root = Directory(reply['root'] as String);
      final handle = _IosSharedHandle(
        root,
        reply['ready'] as bool,
        token,
        _invokeNative,
        reply['protection'] == 'simulated',
      );
      _currentHandle = handle;
      return handle;
    } catch (_) {
      // Release only our request token: a failed concurrent acquisition must
      // never release another engine/request's existing lease.
      try {
        await _invokeNative('release', {'token': token});
      } catch (_) {
        AppFileLogger.log(
          '[shared_storage] acquisition cleanup failed',
          level: 900,
        );
      }
      rethrow;
    }
  }

  static Future<void> _validateRootReply(
    Object? value,
    bool requireReady,
  ) async {
    Never reject(DiagnosticReason reason) =>
        throw SharedStoragePlatformException._(
          DiagnosticStage.root,
          reason,
          point: SharedStorageFailurePoint.root,
        );
    if (value is! Map ||
        value.length != 3 ||
        value['root'] is! String ||
        value['ready'] is! bool ||
        value['protection'] != 'class_c' &&
            value['protection'] != 'simulated') {
      reject(DiagnosticReason.nativeReplyInvalid);
    }
    final path = value['root'] as String;
    if (!path.startsWith('/')) reject(DiagnosticReason.rootRelativePath);
    if (path.contains('\u0000') ||
        path
            .substring(1)
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      reject(DiagnosticReason.invalidCanonicalRoot);
    }
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      reject(DiagnosticReason.rootSymlinkEscape);
    }
    if (type == FileSystemEntityType.notFound) {
      reject(DiagnosticReason.rootMissing);
    }
    if (type != FileSystemEntityType.directory) {
      reject(DiagnosticReason.rootTypeInvalid);
    }
    // Check every component: aliases and intermediate links are never admitted.
    var parent = Directory(path).parent;
    while (parent.path != parent.parent.path) {
      if (await FileSystemEntity.isLink(parent.path)) {
        reject(DiagnosticReason.rootSymlinkEscape);
      }
      parent = parent.parent;
    }
    if (await Directory(path).resolveSymbolicLinks() != path) {
      reject(DiagnosticReason.invalidCanonicalRoot);
    }
    if (requireReady && value['ready'] != true) {
      reject(DiagnosticReason.nativeReadinessMissing);
    }
  }
}

class _FixtureSecrets implements SecretStore {
  _FixtureSecrets(this.handle);
  final _IosSharedHandle Function() handle;
  @override
  Future<String?> read(String key) async =>
      await handle()._call('fixtureRead', {'key': key}) as String?;
  @override
  Future<void> write(String key, String value) async {
    await handle()._call('fixtureWrite', {'key': key, 'value': value});
  }

  @override
  Future<void> delete(String key) async {
    await handle()._call('fixtureDelete', {'key': key});
  }
}

class _IosSharedHandle implements SharedStorageHandle, SecretStore {
  _IosSharedHandle(
    this.root,
    this.nativeReady,
    this._token,
    this._invoke,
    this.simulated,
  );
  final bool simulated;
  @override
  final Directory root;
  @override
  final bool nativeReady;
  final String _token;
  final SharedStorageInvoke _invoke;
  bool _released = false;
  @override
  SecretStore get secrets => this;
  @override
  Future<void> verifyProtection() async {
    await _call('treeProtection', {});
  }

  Future<Object?> _call(String method, Map<String, Object> args) {
    if (_released) throw StateError('Shared storage lease released');
    return _invoke(method, {'token': _token, ...args});
  }

  @override
  Future<String?> read(String key) async {
    final value = await _call('read', {'key': key});
    if (value == null) return null;
    if (value is! String || value.isEmpty) {
      throw StateError('Shared protected item unavailable');
    }
    return value;
  }

  @override
  Future<void> write(String key, String value) async {
    await _call('write', {'key': key, 'value': value});
  }

  @override
  Future<void> delete(String key) async {
    await _call('delete', {'key': key});
  }

  @override
  Future<void> release() async {
    if (_released) return;
    await _invoke('release', {'token': _token});
    _released = true;
  }
}
