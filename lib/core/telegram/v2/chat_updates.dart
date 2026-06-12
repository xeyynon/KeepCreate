// Turns Bot API getUpdates results into chats the user can pick during
// setup (the user never types a chat id).
import '../../crypto/drive_keys.dart';

/// Applies [updates] (in update_id order) to [known], keyed by chat id.
/// - a private chat that sent the bot a message is added;
/// - a channel/group is added when the bot's my_chat_member status becomes
///   "administrator", and removed when it becomes anything else (left,
///   kicked, member, restricted);
/// - a channel post (only delivered to a bot that is an admin there) adds
///   that channel.
void applyChatUpdates(List<dynamic> updates, Map<String, ChatCandidate> known) {
  for (final u in updates) {
    if (u is! Map) continue;
    final message = u['message'];
    if (message is Map && message['chat'] is Map) {
      final chat = message['chat'] as Map;
      if (chat['type'] == 'private') _add(chat, known);
    }
    final post = u['channel_post'];
    if (post is Map && post['chat'] is Map) {
      final chat = post['chat'] as Map;
      if (chat['type'] == 'channel') _add(chat, known);
    }
    final member = u['my_chat_member'];
    if (member is Map && member['chat'] is Map) {
      final chat = member['chat'] as Map;
      final type = chat['type'];
      if (type == 'channel' || type == 'group' || type == 'supergroup') {
        final status = (member['new_chat_member'] is Map) ? member['new_chat_member']['status'] : null;
        if (status == 'administrator') {
          _add(chat, known);
        } else {
          known.remove('${chat['id']}');
        }
      }
    }
  }
}

void _add(Map chat, Map<String, ChatCandidate> known) {
  final id = chat['id'];
  if (id == null) return;
  final type = '${chat['type']}';
  String title;
  if (type == 'private') {
    title = [chat['first_name'], chat['last_name']].whereType<String>().join(' ').trim();
    if (title.isEmpty && chat['username'] is String) title = '@${chat['username']}';
  } else {
    title = chat['title'] is String ? chat['title'] as String : '';
  }
  if (title.isEmpty) title = '$id';
  known['$id'] = ChatCandidate(id: '$id', title: title, type: type);
}
