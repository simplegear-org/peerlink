// SPDX-License-Identifier: MPL-2.0
/// Untrusted lookup hint. It grants no storage, identity or delivery authority.
class NotificationMessageHint {
  const NotificationMessageHint._(
    this.senderPeerId,
    this.messageId,
    this.conversationId,
    this.recipientPeerId,
    this.group,
  );
  final String senderPeerId;
  final String messageId;
  final String conversationId;
  final String? recipientPeerId;
  final bool group;

  static NotificationMessageHint? fromWire(Object? value) {
    if (value is! Map ||
        value.length != 5 ||
        value['purpose'] != 'message_wakeup') {
      return null;
    }
    final group = value['type'] == 'group_update';
    if (!group && value['type'] != 'direct_update') return null;
    String? field(String key) {
      final item = value[key];
      if (item is! String ||
          item.isEmpty ||
          item.length > 512 ||
          item.trim() != item ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(item)) {
        return null;
      }
      return item;
    }

    final sender = field('senderUserId');
    final message = field('lastSeq');
    final scope = field(group ? 'groupId' : 'directPeerId');
    if (sender == null || message == null || scope == null) return null;
    return NotificationMessageHint._(
      sender,
      message,
      group ? scope : sender,
      group ? null : scope,
      group,
    );
  }
}
