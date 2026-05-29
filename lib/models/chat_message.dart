/// Represents a single chat message in a room.
class ChatMessage {
  final String id;
  final String? eventId;
  final bool isSystem;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;
  final String body;
  final String? formattedBody;
  final String? imageSource;
  final String? imageThumbnailSource;
  final int? imageWidth;
  final int? imageHeight;
  final DateTime timestamp;
  final bool isMe;
  final bool canDelete;
  final String? replyToEventId;

  bool get hasImage => imageSource != null;

  String get previewText {
    if (body.trim().isNotEmpty) {
      return body.trim().replaceAll(RegExp(r'\s+'), ' ');
    }
    if (hasImage) {
      return 'Image';
    }
    return 'Message';
  }

  const ChatMessage({
    required this.id,
    this.eventId,
    this.isSystem = false,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    required this.body,
    this.formattedBody,
    this.imageSource,
    this.imageThumbnailSource,
    this.imageWidth,
    this.imageHeight,
    required this.timestamp,
    this.isMe = false,
    this.canDelete = false,
    this.replyToEventId,
  });
}
