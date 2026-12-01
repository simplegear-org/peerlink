// SPDX-License-Identifier: MPL-2.0
import 'package:peerlink/core/security/group_key_delivery.dart';
import 'package:peerlink/core/security/secret_state_box.dart';
import 'package:peerlink/core/runtime/structured_diagnostic.dart';
import 'package:peerlink/core/runtime/app_file_logger.dart';
import 'chat_outbound_codec.dart';

/// Revalidate persisted reliable operations, including operations created by
/// older clients, immediately before the transport submits them to Relay.
class GroupTransportAdmission {
  const GroupTransportAdmission(
    this.keys,
    this.codec,
    this.readMetadata,
    this.localPeer,
  );
  final SecretStateBox keys;
  final ChatOutboundCodec codec;
  final Future<Object?> Function(List<String>) readMetadata;
  final String localPeer;

  Future<bool> allows(
    String target,
    Map<String, dynamic> payload,
    List<String>? recipients,
  ) async {
    final text = payload['text'];
    if (text is! String) return false;
    final ack = payload['kind'] == 'groupKeyAck';
    final control = ack || payload['kind'] == 'groupKey';
    if (!control &&
        (recipients == null ||
            !text.startsWith(ChatOutboundCodec.groupSecurePrefix))) {
      return true;
    }
    return AppFileLogger.context.trace(
      DiagnosticEventCode.groupKeyRecovery,
      DiagnosticComponent.chat,
      DiagnosticStage.admission,
      () async {
        final key = ack
            ? ChatOutboundCodec.decodeGroupKeyAck(text)
            : control
            ? codec.decodeGroupKeyPayload(text)
            : null;
        final id = control ? (key?['groupId']) : target;
        if (id is! String) return false;
        final path = ['state.v1', id];
        final meta = await readMetadata(path);
        if (meta is! Map ||
            meta['deletedAtMs'] != null ||
            meta['memberPeerIds'] is! List) {
          return false;
        }
        final members = (meta['memberPeerIds'] as List)
            .whereType<String>()
            .toSet();
        if (!members.contains(localPeer)) return false;
        final provider = keys;
        final ledger = provider is GroupKeyDeliveryProvider
            ? (provider as GroupKeyDeliveryProvider).deliveryStore
            : null;
        if (ledger == null) return false;
        Future<bool> authorityStillCurrent() async {
          final latest = await readMetadata(path);
          if (latest is! Map ||
              latest['deletedAtMs'] != null ||
              latest['ownerPeerId'] != meta['ownerPeerId'] ||
              latest['delegationVersion'] != meta['delegationVersion']) {
            return false;
          }
          bool samePeers(String field) {
            final before =
                (meta[field] as List?)?.whereType<String>().toSet() ??
                <String>{};
            final after =
                (latest[field] as List?)?.whereType<String>().toSet() ??
                <String>{};
            return before.length == after.length && before.containsAll(after);
          }

          return samePeers('memberPeerIds') && samePeers('adminPeerIds');
        }

        if (ack) {
          final version = key?['keyVersion'];
          final fingerprint = key?['keyFingerprint'];
          return version is int &&
              fingerprint is String &&
              key?['senderPeerId'] == localPeer &&
              members.contains(target) &&
              (target == meta['ownerPeerId'] ||
                  meta['adminPeerIds'] is List &&
                      (meta['adminPeerIds'] as List).contains(target)) &&
              await ledger.owesAck((
                groupId: id,
                version: version,
                peer: target,
                fingerprint: fingerprint,
                ack: true,
              )) &&
              await authorityStillCurrent();
        }
        if (control) {
          final version = key?['keyVersion'];
          if (!members.contains(target) ||
              version is! int ||
              key?['groupKey'] is! String ||
              !(localPeer == meta['ownerPeerId'] ||
                  meta['adminPeerIds'] is List &&
                      (meta['adminPeerIds'] as List).contains(localPeer))) {
            return false;
          }
          if (await ledger.hasEpoch(id, version)) {
            return await ledger.authorizedKey(id, version, target) ==
                    key!['groupKey'] &&
                await authorityStillCurrent();
          }
          if (provider is! HistoricalSecretStateBox) return false;
          final current = await (provider as HistoricalSecretStateBox)
              .readCurrent(id);
          return current?.version == version &&
              current?.keyBase64 == key!['groupKey'] &&
              await ledger.admits(id, version, members) &&
              await authorityStillCurrent();
        }
        return members.containsAll(recipients!) &&
            await ledger.admits(
              id,
              codec.groupSecureKeyVersionHint(text, groupId: id),
              members,
            ) &&
            await authorityStillCurrent();
      },
      checkpoint: DiagnosticCheckpoint.groupKeyOutgoingAdmission,
      outcome: (allowed) =>
          allowed ? DiagnosticResult.success : DiagnosticResult.deferred,
      reason: (allowed) => allowed
          ? DiagnosticReason.none
          : DiagnosticReason.groupKeyRepairMembershipChanged,
    );
  }
}
