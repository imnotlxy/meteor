/// A summary of a Matrix room's current state.
///
/// Contains information needed to display the room in a list, such as
/// name, avatar, last message, and unread counts.
class RoomSummary {
  final String id;
  final String name;
  final String? avatarUrl;
  final bool isEncrypted;
  final bool isPinned;
  final RoomMessageBrief? lastMessage;
  final int unreadCount;
  final int unreadMentionsCount;

  const RoomSummary({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.isEncrypted = false,
    this.isPinned = false,
    this.lastMessage,
    this.unreadCount = 0,
    this.unreadMentionsCount = 0,
  });

  RoomSummary copyWith({
    String? id,
    String? name,
    String? avatarUrl,
    bool? isEncrypted,
    bool? isPinned,
    RoomMessageBrief? lastMessage,
    int? unreadCount,
    int? unreadMentionsCount,
  }) {
    return RoomSummary(
      id: id ?? this.id,
      name: name ?? this.name,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      isEncrypted: isEncrypted ?? this.isEncrypted,
      isPinned: isPinned ?? this.isPinned,
      lastMessage: lastMessage ?? this.lastMessage,
      unreadCount: unreadCount ?? this.unreadCount,
      unreadMentionsCount: unreadMentionsCount ?? this.unreadMentionsCount,
    );
  }
}

/// A brief summary of a message in a room.
class RoomMessageBrief {
  final String content;
  final DateTime timestamp;
  final String senderName;

  const RoomMessageBrief({
    required this.content,
    required this.timestamp,
    required this.senderName,
  });
}
