// SPDX-License-Identifier: MPL-2.0

class PeerDisplayName {
  static String resolve({
    required String peerId,
    String? contactName,
    String? profileName,
    bool compact = true,
  }) {
    final id = peerId.trim();
    final contact = contactName?.trim() ?? '';
    if (contact.isNotEmpty && contact != id) return contact;
    final profile = profileName?.trim() ?? '';
    if (profile.isNotEmpty) return profile;
    if (id.isEmpty) return '?';
    return compact ? shortPeerId(id) : id;
  }

  static String shortPeerId(String peerId) {
    final id = peerId.trim();
    return id.length <= 8
        ? id
        : '${id.substring(0, 4)}...${id.substring(id.length - 4)}';
  }
}
