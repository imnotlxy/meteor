/// Represents a single chat message in a room.
class ChatMessage {
  final String id;
  final String senderId;
  final String senderName;
  final String body;
  final DateTime timestamp;
  final bool isMe;

  const ChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.body,
    required this.timestamp,
    this.isMe = false,
  });
}
