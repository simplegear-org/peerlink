import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('core runtime inventory is explicit', () {
    final actual =
        Directory('lib/core/runtime')
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .map((file) => file.uri.pathSegments.last)
            .toList()
          ..sort();

    expect(
      actual,
      equals(_approvedRuntimeFiles),
      reason:
          'New runtime files must be explicitly classified as true runtime '
          'or moved to the owning feature module.',
    );
  });

  test('migrated feature runtime paths remain forwarding exports only', () {
    final violations = <String>[];

    for (final path in _migratedFeatureRuntimeExports) {
      final file = File('lib/core/runtime/$path');
      final content = file.readAsStringSync();
      final hasExport = RegExp(
        r"^\s*export\s+'package:peerlink/features/",
        multiLine: true,
      ).hasMatch(content);
      final declaresRuntimeType = RegExp(
        r'^\s*(class|abstract\s+class|enum|mixin|typedef)\s+',
        multiLine: true,
      ).hasMatch(content);
      if (!hasExport || declaresRuntimeType) {
        violations.add(path);
      }
    }

    expect(
      violations,
      isEmpty,
      reason:
          'Feature-owned runtime compatibility files must not grow new '
          'implementations.',
    );
  });

  test('StorageService does not keep static mutable application state', () {
    final content = File(
      'lib/core/runtime/storage_service.dart',
    ).readAsStringSync();
    final violations = RegExp(
      r'^\s*static\s+(?!const\b)(?:final\s+)?[A-Za-z_<][^=;{]*\s+_\w+',
      multiLine: true,
    ).allMatches(content).map((match) => match.group(0)!.trim()).toList();

    expect(
      violations,
      isEmpty,
      reason:
          'StorageService runtime state must belong to instance lifetime, '
          'not static mutable application state.',
    );
  });

  test('StorageService public API is legacy baseline or low-level storage', () {
    final source = File(
      'lib/core/runtime/storage_service.dart',
    ).readAsStringSync().split('class ApplicationStateBox').first;
    final publicMethods = RegExp(
      r'^\s{2}(?:@visibleForTesting\s*\n\s*)?(?:static\s+)?'
      r'(?:Future<[^>]+>|ApplicationStateBox|bool)\s+([A-Za-z]\w*)\s*\(',
      multiLine: true,
    ).allMatches(source).map((match) => match.group(1)!).toSet();
    final unclassified =
        publicMethods
            .difference(_storageServiceFeatureApiBaseline)
            .difference(_approvedLowLevelStorageOperations)
            .toList()
          ..sort();

    expect(
      unclassified,
      isEmpty,
      reason:
          'StorageService may retain only the documented legacy '
          'feature-specific API or explicitly classified low-level storage '
          'operations. New feature business APIs belong to feature stores.',
    );
  });

  test('StorageService does not expose call log business API', () {
    final content = File(
      'lib/core/runtime/storage_service.dart',
    ).readAsStringSync();
    final violations = <String>[
      'readCallLogs',
      'prependCallLog',
      'deleteCallLog',
    ].where(content.contains).toList();

    expect(
      violations,
      isEmpty,
      reason: 'Call log operations belong to CallLogRepository.',
    );
  });

  test('StorageService does not expose chat message paging API', () {
    final content = File(
      'lib/core/runtime/storage_service.dart',
    ).readAsStringSync();
    final violations =
        <String>[
          'loadLatestMessages',
          'loadMessagesPage',
          'loadMessagesIndex',
          'getMessageOffsetFromNewest',
          'deleteChatMessagesByIds',
          'readChatMessages',
          'writeChatMessages',
          'upsertChatMessages',
          'loadAllChatSummaries',
          'getChatSummary',
          'saveChatSummaryMap',
          'deleteChatSummaryMap',
        ].where((method) {
          return RegExp(
            r'^\s*Future<[^>]+>\s+' + method + r'\s*\(',
            multiLine: true,
          ).hasMatch(content);
        }).toList();

    expect(
      violations,
      isEmpty,
      reason: 'Chat message paging belongs to ChatRepository.',
    );
  });
}

const _approvedRuntimeFiles = [
  'account_device_event.dart',
  'account_membership_update_payload.dart',
  'account_pairing_payload.dart',
  'android_call_log_service.dart',
  'android_call_notification_service.dart',
  'android_install_referrer_service.dart',
  'app_bootstrap_coordinator.dart',
  'app_data_cleaner_service.dart',
  'app_file_logger.dart',
  'app_interaction_gate.dart',
  'app_storage_stats.dart',
  'application_persistence.dart',
  'avatar_service.dart',
  'bootstrap_servers_service.dart',
  'call_log_repository.dart',
  'canonical_archive_cleanup.dart', // Existing migration owner; domain proof is supplied by feature owners.
  'canonical_database.dart', // Physical persistence/migration, no feature workflow.
  'canonical_group_key_store.dart', // SQLCipher repository, no crypto/workflow.
  'canonical_shared_admission.dart', // Part of canonical migration readiness; no feature workflow.
  'canonical_shared_relocation.dart', // Part of the existing cross-store migration owner.
  'canonical_storage_migration.dart', // Cross-store readiness/cleanup; no domain workflows.
  'chat_database.dart',
  'contact_name_resolver.dart',
  'contacts_repository.dart',
  'deep_link_service.dart',
  'diagnostic_log.dart',
  'diagnostic_privacy.dart', // Pure cross-cutting sink vocabulary; no state/workflow.
  'file_read_isolate.dart',
  'group_key_promotion.dart', // Compatibility persistence/equivalence cleanup.
  'infrastructure_routing_service.dart',
  'initial_server_config_bootstrapper.dart',
  'ios_callkit_service.dart',
  'ios_media_reconciliation.dart',
  'ios_storage_root_migration.dart',
  'main_isolate_stall_diagnostics.dart',
  'media_gallery_service.dart',
  'media_path_codec.dart',
  'moderation_api_client.dart',
  'moderation_delivery_service.dart',
  'moderation_policy_service.dart',
  'moderation_report_models.dart',
  'moderation_report_service.dart',
  'network_config.dart',
  'network_dependencies.dart',
  'network_event.dart',
  'network_event_bus.dart',
  'network_state.dart',
  'peer_access_control_service.dart',
  'push_access_policy_sync_service.dart',
  'push_device_registration_service.dart',
  'push_server_sharing_preferences.dart',
  'push_servers_service.dart',
  'push_token_service.dart',
  'reconnect_scheduler.dart',
  'relay_servers_service.dart',
  'runtime_servers_merge_orchestrator.dart',
  'secure_storage_platform_options.dart',
  'secure_storage_wrapper.dart',
  'self_hosted_deploy_command_builder.dart',
  'self_hosted_deploy_service.dart',
  'server_availability.dart',
  'server_availability_poller.dart',
  'server_availability_provider.dart',
  'server_availability_service.dart',
  'server_config_payload.dart',
  'server_endpoint_normalizer.dart',
  'server_health_coordinator.dart',
  'server_health_probe_worker.dart',
  'server_runtime_utils.dart',
  'server_update.dart',
  'server_update_callback_registry.dart',
  'server_update_parser.dart',
  'server_update_storage_merger.dart',
  'source_metadata.dart',
  'sqlite_reliable_delivery_ledger.dart',
  'startup_diagnostics.dart',
  // Immutable progress contract of the existing physical storage/startup owner.
  'storage_migration_progress.dart',
  'storage_service.dart',
  'storage_service_media.dart',
  'storage_service_migrations.dart',
  'storage_service_paths.dart',
  'structured_diagnostic.dart', // Cross-cutting typed context/sinks; no feature workflow or storage effects.
  'terms_acceptance_service.dart',
  'turn_servers_service.dart',
];

const _migratedFeatureRuntimeExports = [
  'android_install_referrer_service.dart',
  'android_call_log_service.dart',
  'android_call_notification_service.dart',
  'avatar_service.dart',
  'call_log_repository.dart',
  'chat_database.dart',
  'contact_name_resolver.dart',
  'contacts_repository.dart',
  'ios_callkit_service.dart',
];

const _storageServiceFeatureApiBaseline = {
  'getCalls',
  'getContacts',
  'getGroupKeys',
  'getGroupMeta',
  'deleteChatMessages',
  'acquireMedia',
  'openMedia', // Narrow on-demand media access; no domain workflow.
  'saveMediaBytes',
  'saveMediaFile',
  'deleteMediaFile',
  'deletePeerMediaDirectory',
  'isManagedMediaPath',
  'recoverMediaFromLegacy',
};

const _approvedLowLevelStorageOperations = {
  'readMediaBytes', // Bounded authenticated PLM1 bytes; no presentation temp or domain workflow.
  'initBoundedInbound', // Existing-only SQLCipher projection, no domain workflow/migration.
  'importPickedMedia', // Typed source -> existing encrypted media owner/recovery journal.
  'acquireSharedMedia', // Existing presentation lease with bounded external-reader grace.
  'cleanupPickedMedia', // Validated journal cleanup; Chat owns message commit.
  'findMediaThumbnail', // Encrypted derived-object lookup owned by media storage.
  'linkMediaThumbnail', // Persistence relation only; generation stays in Chat.
  'createWritableMedia', // Storage-owned temporary plaintext lease; not feature workflow.
  'dispose',
  'init',
  'initLightweight',
  'initForTesting',
  'resetForTesting',
  'getSettings',
  'computeAppStorageBreakdown',
  'clearManagedMediaStorage',
  'clearMessagesDatabase',
  'clearSettingsAndServiceData',
};
