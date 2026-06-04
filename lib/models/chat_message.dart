/// A grouped emoji reaction attached to a chat message.
class ChatMessageReaction {
  final String key;
  final int count;
  final bool isMe;

  const ChatMessageReaction({
    required this.key,
    required this.count,
    this.isMe = false,
  });
}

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
  final String? audioSource;
  final String? audioMimeType;
  final int? audioDurationMillis;
  final int? audioSize;
  final List<int> audioWaveform;
  final bool isVoiceMessage;
  final DateTime timestamp;
  final bool isMe;
  final bool canDelete;
  final bool canEdit;
  final bool isEdited;
  final List<ChatMessageReaction> reactions;
  final String? replyToEventId;

  bool get hasImage => imageSource != null;

  bool get hasAudio => audioSource != null;

  Duration? get audioDuration => audioDurationMillis == null
      ? null
      : Duration(milliseconds: audioDurationMillis!);

  String get previewText {
    if (body.trim().isNotEmpty) {
      return body.trim().replaceAll(RegExp(r'\s+'), ' ');
    }
    if (hasImage) {
      return 'Image';
    }
    if (hasAudio) {
      return isVoiceMessage ? 'Voice message' : 'Audio';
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
    this.audioSource,
    this.audioMimeType,
    this.audioDurationMillis,
    this.audioSize,
    this.audioWaveform = const [],
    this.isVoiceMessage = false,
    required this.timestamp,
    this.isMe = false,
    this.canDelete = false,
    this.canEdit = false,
    this.isEdited = false,
    this.reactions = const [],
    this.replyToEventId,
  });
}
