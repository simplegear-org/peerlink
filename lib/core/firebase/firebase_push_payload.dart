// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'package:peerlink/core/runtime/server_endpoint_normalizer.dart';
import 'dart:convert';

import '../calls/call_models.dart';
import '../security/group_key_version_hint.dart';

class FirebasePushPayload {
  final Map<String, dynamic> root;
  final Map<String, dynamic>? nestedData;
  final String type;
  final String senderPeerId;
  final String callId;
  final String callAction;
  final String mediaType;
  final String relayMessageId;
  final String groupId;
  final String directPeerId;
  final String notificationText;
  final String purpose;

  const FirebasePushPayload({
    required this.root,
    required this.nestedData,
    required this.type,
    required this.senderPeerId,
    required this.callId,
    required this.callAction,
    required this.mediaType,
    required this.relayMessageId,
    required this.groupId,
    required this.directPeerId,
    required this.notificationText,
    required this.purpose,
  });

  factory FirebasePushPayload.fromMap(Map<String, dynamic> data) {
    final nestedData = _extractNestedData(data);
    return FirebasePushPayload(
      root: Map<String, dynamic>.from(data),
      nestedData: nestedData,
      type: (_readString(data, nestedData, const <String>['type']) ?? '')
          .toLowerCase(),
      senderPeerId:
          _readString(data, nestedData, const <String>[
            'fromPeerId',
            'peerId',
            'callerUserId',
            'senderUserId',
          ]) ??
          '',
      callId:
          _readString(data, nestedData, const <String>['callId', 'call_id']) ??
          '',
      callAction:
          (_readString(data, nestedData, const <String>[
                    'callAction',
                    'call_action',
                  ]) ??
                  '')
              .toLowerCase(),
      mediaType:
          (_readString(data, nestedData, const <String>[
                    'mediaType',
                    'media_type',
                  ]) ??
                  '')
              .toLowerCase(),
      relayMessageId:
          _readString(data, nestedData, const <String>['relayMessageId']) ??
          _readNestedString(
            _readValue(data, nestedData, const <String>['relay']),
            'relayMessageId',
          ) ??
          '',
      groupId: _readString(data, nestedData, const <String>['groupId']) ?? '',
      directPeerId:
          _readString(data, nestedData, const <String>['directPeerId']) ?? '',
      notificationText:
          _readString(data, nestedData, const <String>['message', 'text']) ??
          '',
      purpose: (_readString(data, nestedData, const <String>['purpose']) ?? '')
          .toLowerCase(),
    );
  }

  bool get isCallEnd => callAction == 'end' || mediaType == 'end';

  bool get isCallInvite => type == 'call_invite' && !isCallEnd;

  bool get isCallPayload => isCallInvite || isCallEnd;

  bool get isVideoCall => mediaType == CallMediaType.video.name;

  CallMediaType get callMediaType =>
      isVideoCall ? CallMediaType.video : CallMediaType.audio;

  String get callPeerId => senderPeerId;

  bool get hasPeerAndCallId => callPeerId.isNotEmpty && callId.isNotEmpty;

  bool get isAccountMembershipUpdate => type == 'account_membership_update';

  bool get isGroupMembersUpdate =>
      type == 'group_members_update' || type == 'group_members';

  bool get isWakeUpOnly =>
      _readValue(root, nestedData, const <String>['wakeUpOnly']) == true ||
      _readValue(root, nestedData, const <String>[
            'wakeUpOnly',
          ])?.toString().toLowerCase() ==
          'true';

  /// Control pushes have an explicit schema marker; presentation must never
  /// infer this from an empty body.
  bool get isInternalControl =>
      isWakeUpOnly ||
      isGroupMembersUpdate ||
      type == 'delegation_request' ||
      type == 'delegation_response' ||
      type == 'group_key' ||
      type == 'group_key_update' ||
      type == 'relay_wakeup' ||
      type == 'delivery_wakeup';

  /// Untrusted optional hint; never admits a key or authorizes a request.
  int? get groupKeyVersionHint {
    if (groupId.isEmpty ||
        !(type == 'group_update' || (type == 'direct_update' && isWakeUpOnly))) {
      return null;
    }
    return parseGroupKeyVersionHint(
      _readValue(root, nestedData, const <String>['keyVersion']),
    );
  }

  bool get isMessageWakeup =>
      purpose == 'message_wakeup' ||
      (purpose.isEmpty && isMessageLike && !isInternalControl);

  bool get isControlWakeup => purpose == 'control_wakeup' || isInternalControl;

  bool get isCallWakeup => purpose == 'call' || isCallPayload;

  bool get isModerationPolicy => type == 'moderation_policy';

  String get moderationPolicyState =>
      (_readString(root, nestedData, const <String>['policyState']) ?? '')
          .toLowerCase();

  bool get isModerationBan => moderationPolicyState == 'banned';

  bool get isModerationWarning => moderationPolicyState == 'warning';

  Object? get rawSignedModerationStatus =>
      _readValue(root, nestedData, const <String>['signedStatus']);

  bool get isMessageLike =>
      type == 'group_update' || type == 'message' || type == 'direct_update';

  bool get hasRelayHint =>
      relayMessageId.isNotEmpty ||
      groupId.isNotEmpty ||
      directPeerId.isNotEmpty;

  Object? get rawServers =>
      _readValue(root, nestedData, const <String>['servers']);

  Object? get rawPriorityServers =>
      _readValue(root, nestedData, const <String>['priority_servers']);

  Object? get rawRelay => _readValue(root, nestedData, const <String>['relay']);

  List<String> get relayServers {
    final relay = _decodeNestedMap(rawRelay);
    if (relay == null) {
      return const <String>[];
    }
    final servers = relay['servers'];
    if (servers is! List) {
      return const <String>[];
    }
    return servers
        .map((item) => item.toString().trim())
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false)
      ..sort();
  }

  List<String> get availableRelayServers {
    final raw = rawServers;
    final servers = _decodeNestedMap(raw);
    final relay = servers?['relay'];
    if (relay is! List) {
      return const <String>[];
    }
    return relay
        .map((item) => ServerEndpointNormalizer.normalizeRelay(item.toString()))
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false)
      ..sort();
  }

  Object? get rawAccountMembershipUpdate =>
      _readValue(root, nestedData, const <String>['accountMembershipUpdate']);

  Object? get rawGroupMembers =>
      _readValue(root, nestedData, const <String>['groupMembers']);

  static Map<String, dynamic>? _extractNestedData(Map<String, dynamic> data) {
    return _decodeNestedMap(data['data']) ?? _decodeNestedMap(data['payload']);
  }

  static Map<String, dynamic>? _decodeNestedMap(Object? raw) {
    if (raw is Map) {
      return raw.map((key, value) => MapEntry(key.toString(), value));
    }
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return decoded.map((key, value) => MapEntry(key.toString(), value));
        }
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  static String? _readString(
    Map<String, dynamic> data,
    Map<String, dynamic>? nestedData,
    List<String> keys,
  ) {
    final value = _readValue(data, nestedData, keys);
    final normalized = value?.toString().trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }

  static String? _readNestedString(Object? raw, String key) {
    final nested = _decodeNestedMap(raw);
    final value = nested?[key]?.toString().trim();
    return value == null || value.isEmpty ? null : value;
  }

  static Object? _readValue(
    Map<String, dynamic> data,
    Map<String, dynamic>? nestedData,
    List<String> keys,
  ) {
    for (final key in keys) {
      if (data.containsKey(key)) {
        return data[key];
      }
      if (nestedData != null && nestedData.containsKey(key)) {
        return nestedData[key];
      }
    }
    return null;
  }
}
