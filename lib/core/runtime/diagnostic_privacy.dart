// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

/// A finite classification of known media guards, never their exception text.
String mediaFailureDiagnosticType(Object error) {
  if (error is StateError) {
    const guards = {
      'Media platform worker unavailable': 'MediaWorkerUnavailable',
      'Encrypted media validation failed': 'MediaValidationFailed',
      'Media content integrity conflict': 'MediaIntegrityConflict',
      'Media index validation failed': 'MediaIndexValidationFailed',
      'Media source changed during import': 'MediaSourceChanged',
      'Picker source changed type': 'PickerSourceChanged',
      'Picker recovery evidence budget exceeded': 'PickerBudgetExceeded',
      'Picker recovery reference limit reached': 'PickerReferenceLimit',
      'Picker inventory limit reached': 'PickerInventoryLimit',
      'Media store closed': 'MediaStoreClosed',
      'Media storage not ready': 'MediaStoreNotReady',
      'Application mutation lease is unavailable': 'MediaLeaseUnavailable',
      'Reached maximum depth': 'CryptoChannelDepth',
      'The BackgroundIsolateBinaryMessenger.instance value is invalid '
              'until BackgroundIsolateBinaryMessenger.ensureInitialized is executed.':
          'BackgroundMessengerUnavailable',
    };
    return guards[error.message] ?? 'StateError';
  }
  // This remains an untrusted producer value. sanitizedDiagnostic accepts only
  // its own exact finite lookup below; arbitrary runtime types become "other".
  return error.runtimeType.toString();
}

/// Unstructured producers are untrusted: never copy their values, names,
/// exception descriptions, hashes or stack frames into plaintext diagnostics.
/// Only this finite vocabulary may cross the diagnostic boundary.
String sanitizedDiagnostic(String message, {bool failure = false}) {
  // Resolve producer values through finite vocabularies only. In particular,
  // runtimeType and exception messages are never copied into diagnostics.
  const mediaFailures = {
    '[media] picker operation failed type=': 'picker',
    '[chat_ui] enqueue media failed type=': 'enqueue',
  };
  const failureKinds = {
    'StateError': 'state',
    'ArgumentError': 'argument',
    'FileSystemException': 'file_system',
    'FormatException': 'format',
    'PlatformException': 'platform',
    'MissingPluginException': 'missing_plugin',
    'UnsupportedError': 'unsupported',
    'TimeoutException': 'timeout',
    'HttpException': 'http',
    'SocketException': 'socket',
    '_ClientSocketException': 'socket',
    'IsolateSpawnException': 'worker_spawn',
    'SecretBoxAuthenticationError': 'authentication',
    'RelayUnavailableException': 'relay_unavailable',
    'RelayWriteException': 'relay_write',
    'TypeError': 'type',
    '_TypeError': 'type',
    'SqliteException': 'database',
    'MediaWorkerUnavailable': 'worker_unavailable',
    'MediaValidationFailed': 'validation_failed',
    'MediaIntegrityConflict': 'integrity_conflict',
    'MediaIndexValidationFailed': 'index_validation_failed',
    'MediaSourceChanged': 'source_changed',
    'PickerSourceChanged': 'picker_source_changed',
    'PickerBudgetExceeded': 'picker_budget',
    'PickerReferenceLimit': 'picker_reference_limit',
    'PickerInventoryLimit': 'picker_inventory_limit',
    'MediaStoreClosed': 'store_closed',
    'MediaStoreNotReady': 'store_not_ready',
    'MediaLeaseUnavailable': 'lease_unavailable',
    'CryptoChannelDepth': 'crypto_channel_depth',
    'BackgroundMessengerUnavailable': 'background_messenger_unavailable',
  };
  if (message == '[relay_media] receive decision=deferred') {
    return 'event=diagnostic category=media_receive decision=deferred';
  }
  final receive = RegExp(
    r'^\[relay_media\] receive stage=(localRead|download|network|decode|decrypt|save|stageUpdate|messageUpdate) event=(start|success|failure) elapsed_ms=([0-9]{1,8}) type=([A-Za-z_]+)$',
  ).firstMatch(message);
  if (receive != null) {
    return 'event=diagnostic category=media_receive stage=${receive[1]} '
        'result=${receive[2]} elapsed_ms=${receive[3]} '
        'kind=${receive[4] == 'none' ? 'none' : failureKinds[receive[4]] ?? 'other'}';
  }
  final receiveProgress = RegExp(
    r'^\[relay_media\] receive progress percent=(unknown|0|10|20|30|40|50|60|70|80|90|100) elapsed_ms=([0-9]{1,8})$',
  ).firstMatch(message);
  if (receiveProgress != null) {
    return 'event=diagnostic category=media_receive progress=${receiveProgress[1]} elapsed_ms=${receiveProgress[2]}';
  }
  final fetchStatus = RegExp(
    r'^\[relay_http\] blob-fetch result status=(0|[1-5][0-9]{2})$',
  ).firstMatch(message);
  if (fetchStatus != null) {
    return 'event=diagnostic category=relay_download status=${fetchStatus[1]}';
  }
  final upload = RegExp(
    r'^\[relay_http\] blob-upload result stage=(chunk|complete) status=(0|[1-5][0-9]{2})$',
  ).firstMatch(message);
  if (upload != null) {
    return 'event=diagnostic category=relay_upload stage=${upload[1]} status=${upload[2]}';
  }
  final timing = RegExp(
    r'^\[media\] timing stage=(picker_import|outbound_read|outbound_encrypt|received_stage|relay_upload) elapsed_ms=([0-9]{1,8})$',
  ).firstMatch(message);
  if (timing != null) {
    return 'event=diagnostic category=media_timing stage=${timing[1]} elapsed_ms=${timing[2]}';
  }
  final outbound = RegExp(
    r'^\[chat_media\] outgoing failure stage=(local|upload|reference|sent_commit) type=([A-Za-z_]+)$',
  ).firstMatch(message);
  if (outbound != null) {
    return 'event=diagnostic category=media_send stage=${outbound[1]} '
        'failure=true kind=${failureKinds[outbound[2]] ?? 'other'}';
  }
  for (final entry in mediaFailures.entries) {
    if (message.startsWith(entry.key)) {
      final kind = failureKinds[message.substring(entry.key.length)] ?? 'other';
      return 'event=diagnostic category=media_send stage=${entry.value} '
          'failure=true kind=$kind';
    }
  }
  const categories = [
    'chat_media',
    'relay_media',
    'invite',
    'media',
    'chat',
    'push',
    'fcm',
    'main',
    'flutter_error',
    'platform_error',
    'zone_error',
    'background_fetch',
  ];
  final category = categories.firstWhere(
    (value) => message.startsWith('[$value]'),
    orElse: () => 'runtime',
  );
  return 'event=diagnostic category=$category '
      'event_code=UNCLASSIFIED_EVENT reason_code=${failure ? 'unclassified_error' : 'none'} '
      'failure=$failure';
}
