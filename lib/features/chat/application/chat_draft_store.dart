import '../domain/message.dart';

/// Bounded process-local composer state, owned by the persistent chat graph.
/// Returning from another tab restores text/reply without retaining widgets.
class ChatDraft {
  const ChatDraft({this.text = '', this.replyTo});
  final String text;
  final Message? replyTo;
}

class ChatDraftStore {
  final _drafts = <String, ChatDraft>{};
  static const capacity = 100;

  ChatDraft read(String peerId) => _drafts[peerId] ?? const ChatDraft();

  void write(String peerId, ChatDraft draft) {
    _drafts.remove(peerId);
    if (draft.text.isEmpty && draft.replyTo == null) return;
    _drafts[peerId] = draft;
    if (_drafts.length > capacity) _drafts.remove(_drafts.keys.first);
  }

  void clear() => _drafts.clear();
}
