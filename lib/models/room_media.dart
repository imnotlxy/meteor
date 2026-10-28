import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/json.dart';

enum RoomMediaPageDirection { older, newer }

/// An image message reference used by the room media gallery.
class RoomMediaItem {
  final String messageId;
  final String imageSource;
  final String? imageThumbnailSource;
  final String? imageBlurhash;
  final int? imageWidth;
  final int? imageHeight;
  final DateTime timestamp;

  /// MSC4193 spoiler; such images stay out of the gallery until revealed.
  final bool isSpoiler;

  const RoomMediaItem({
    required this.messageId,
    required this.imageSource,
    this.imageThumbnailSource,
    this.imageBlurhash,
    this.imageWidth,
    this.imageHeight,
    required this.timestamp,
    this.isSpoiler = false,
  });

  factory RoomMediaItem.fromJson(JsonMap json) {
    return RoomMediaItem(
      messageId: json.string('messageId'),
      imageSource: json.string('imageSource'),
      imageThumbnailSource: json.stringOrNull('imageThumbnailSource'),
      imageBlurhash: json.stringOrNull('imageBlurhash'),
      imageWidth: json.integerOrNull('imageWidth'),
      imageHeight: json.integerOrNull('imageHeight'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      isSpoiler: json.boolean('isSpoiler'),
    );
  }
}

/// One page of the room media gallery.
class RoomMediaPage {
  final List<RoomMediaItem> items;
  final bool reachedBoundary;

  const RoomMediaPage({required this.items, required this.reachedBoundary});

  factory RoomMediaPage.fromJson(JsonMap json) {
    return RoomMediaPage(
      items: json.list('items', RoomMediaItem.fromJson),
      reachedBoundary: json.boolean('reachedBoundary'),
    );
  }
}

/// One page of in-room message search results.
class MessageSearchPage {
  final List<ChatMessage> messages;
  final bool reachedStart;

  const MessageSearchPage({required this.messages, required this.reachedStart});

  factory MessageSearchPage.fromJson(JsonMap json) {
    return MessageSearchPage(
      messages: json.list('messages', ChatMessage.fromJson),
      reachedStart: json.boolean('reachedStart'),
    );
  }
}
