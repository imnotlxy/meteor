/// Represents a single chat message in a room.
class ChatMessage {
  final String id;
  final String? eventId;
  final bool isSystem;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;
  final String body;
  final DateTime timestamp;
  final bool isMe;
  final bool canDelete;

  const ChatMessage({
    required this.id,
    this.eventId,
    this.isSystem = false,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    required this.body,
    required this.timestamp,
    this.isMe = false,
    this.canDelete = false,
  });
}
