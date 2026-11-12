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
  final String? imageFileName;
  final String? imageMimeType;
  final int? imageSize;
  final DateTime timestamp;

  /// MSC4193 spoiler; such images stay out of the gallery until revealed.
  final bool isSpoiler;

  /// Sent by the user, whose own media always shows.
  final bool isMe;

  const RoomMediaItem({
    required this.messageId,
    required this.imageSource,
    this.imageThumbnailSource,
    this.imageBlurhash,
    this.imageWidth,
    this.imageHeight,
    this.imageFileName,
    this.imageMimeType,
    this.imageSize,
    required this.timestamp,
    this.isSpoiler = false,
    this.isMe = false,
  });

  factory RoomMediaItem.fromJson(JsonMap json) {
    return RoomMediaItem(
      messageId: json.string('messageId'),
      imageSource: json.string('imageSource'),
      imageThumbnailSource: json.stringOrNull('imageThumbnailSource'),
      imageBlurhash: json.stringOrNull('imageBlurhash'),
      imageWidth: json.integerOrNull('imageWidth'),
      imageHeight: json.integerOrNull('imageHeight'),
      imageFileName: json.stringOrNull('imageFileName'),
      imageMimeType: json.stringOrNull('imageMimeType'),
      imageSize: json.integerOrNull('imageSize'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      isSpoiler: json.boolean('isSpoiler'),
      isMe: json.boolean('isMe'),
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

enum RoomMediaKind { image, video }

/// An image or video in the room media grid, read from the room's history
/// independently of the open timeline.
class RoomMediaHistoryItem {
  final String eventId;
  final RoomMediaKind kind;

  /// The image itself, or the video file.
  final String source;

  /// A video's own still frame, the only picture a video can have.
  final String? thumbnailSource;
  final String? blurhash;
  final int? width;
  final int? height;
  final Duration? duration;
  final String fileName;
  final String? mimeType;
  final int? size;
  final bool isSpoiler;
  final String? spoilerReason;

  /// Sent by the user, whose own media always shows.
  final bool isMe;
  final DateTime timestamp;

  const RoomMediaHistoryItem({
    required this.eventId,
    required this.kind,
    required this.source,
    this.thumbnailSource,
    this.blurhash,
    this.width,
    this.height,
    this.duration,
    required this.fileName,
    this.mimeType,
    this.size,
    this.isSpoiler = false,
    this.spoilerReason,
    this.isMe = false,
    required this.timestamp,
  });

  factory RoomMediaHistoryItem.fromJson(JsonMap json) {
    final durationMillis = json.integerOrNull('durationMillis');
    return RoomMediaHistoryItem(
      eventId: json.string('eventId'),
      kind: enumFromJson(RoomMediaKind.values, json.string('kind')),
      source: json.string('source'),
      thumbnailSource: json.stringOrNull('thumbnailSource'),
      blurhash: json.stringOrNull('blurhash'),
      width: json.integerOrNull('width'),
      height: json.integerOrNull('height'),
      duration: durationMillis == null
          ? null
          : Duration(milliseconds: durationMillis),
      fileName: json.string('fileName'),
      mimeType: json.stringOrNull('mimeType'),
      size: json.integerOrNull('size'),
      isSpoiler: json.boolean('isSpoiler'),
      spoilerReason: json.stringOrNull('spoilerReason'),
      isMe: json.boolean('isMe'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
    );
  }

  /// The gallery's view of an image item.
  RoomMediaItem toGalleryItem() {
    return RoomMediaItem(
      messageId: eventId,
      imageSource: source,
      imageThumbnailSource: thumbnailSource,
      imageBlurhash: blurhash,
      imageWidth: width,
      imageHeight: height,
      timestamp: timestamp,
      isSpoiler: isSpoiler,
      isMe: isMe,
    );
  }
}

/// One page of the room media grid, newest first.
class RoomMediaHistoryPage {
  final List<RoomMediaHistoryItem> items;

  /// Continues with older media; `null` once the room's start is reached.
  final String? nextToken;

  const RoomMediaHistoryPage({required this.items, this.nextToken});

  factory RoomMediaHistoryPage.fromJson(JsonMap json) {
    return RoomMediaHistoryPage(
      items: json.list('items', RoomMediaHistoryItem.fromJson),
      nextToken: json.stringOrNull('nextToken'),
    );
  }
}

/// The room media of one calendar month in local time.
class RoomMediaMonthGroup {
  /// Midnight on the first day of the month.
  final DateTime month;
  final List<RoomMediaHistoryItem> items;

  const RoomMediaMonthGroup({required this.month, required this.items});
}

/// Groups media by month, newest month first. Items keep their order within
/// a month; a month split across pages still yields a single group.
List<RoomMediaMonthGroup> groupRoomMediaByMonth(
  Iterable<RoomMediaHistoryItem> items,
) {
  final itemsByMonth = <int, List<RoomMediaHistoryItem>>{};
  for (final item in items) {
    final local = item.timestamp.toLocal();
    (itemsByMonth[local.year * 12 + local.month - 1] ??= []).add(item);
  }
  final monthKeys = itemsByMonth.keys.toList()..sort((a, b) => b - a);
  return [
    for (final key in monthKeys)
      RoomMediaMonthGroup(
        month: DateTime(key ~/ 12, key % 12 + 1),
        items: itemsByMonth[key]!,
      ),
  ];
}

/// How much of an encrypted room's history its local index covers.
class SearchIndexCoverage {
  /// When the oldest indexed message was sent.
  final DateTime? oldestIndexed;

  /// Whether nothing older is left to fetch from the server.
  final bool historyComplete;

  /// Whether older messages are being fetched right now.
  final bool backfilling;

  const SearchIndexCoverage({
    this.oldestIndexed,
    this.historyComplete = false,
    this.backfilling = false,
  });

  factory SearchIndexCoverage.fromJson(JsonMap json) {
    final oldestIndexed = json.integerOrNull('oldestIndexed');
    return SearchIndexCoverage(
      oldestIndexed: oldestIndexed == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(oldestIndexed),
      historyComplete: json.boolean('historyComplete'),
      backfilling: json.boolean('backfilling'),
    );
  }
}

/// One page of in-room message search results.
class MessageSearchPage {
  final List<ChatMessage> messages;
  final bool reachedStart;

  /// Whether the homeserver ran the search rather than the client looking
  /// through the history it loaded.
  final bool searchedOnServer;

  /// Whether the local index of an encrypted room answered, which only knows
  /// what this device decrypted.
  final bool searchedIndex;

  /// Continues a server or index search where this page ended.
  final String? serverNextBatch;

  const MessageSearchPage({
    required this.messages,
    required this.reachedStart,
    this.searchedOnServer = false,
    this.searchedIndex = false,
    this.serverNextBatch,
  });

  factory MessageSearchPage.fromJson(JsonMap json) {
    return MessageSearchPage(
      messages: json.list('messages', ChatMessage.fromJson),
      reachedStart: json.boolean('reachedStart'),
      searchedOnServer: json.boolean('searchedOnServer'),
      searchedIndex: json.boolean('searchedIndex'),
      serverNextBatch: json.stringOrNull('serverNextBatch'),
    );
  }
}

/// A message a search across rooms found, and the room it is in.
class GlobalMessageSearchResult {
  final String roomId;
  final ChatMessage message;

  const GlobalMessageSearchResult({
    required this.roomId,
    required this.message,
  });

  factory GlobalMessageSearchResult.fromJson(JsonMap json) {
    return GlobalMessageSearchResult(
      roomId: json.string('roomId'),
      message: ChatMessage.fromJson(json['message'] as JsonMap),
    );
  }
}

/// One page of a search across all rooms of the account, newest first.
class GlobalMessageSearchPage {
  final List<GlobalMessageSearchResult> results;

  /// Gets the next page; null once the search has ended.
  final String? cursor;

  /// Whether unencrypted rooms were searched in what this device holds of
  /// them rather than on the homeserver.
  final bool searchedStoredMessages;

  /// Whether the encrypted rooms were left out: their index is missing or
  /// cannot look for this query.
  final bool skippedEncryptedRooms;

  /// Whether this is the first page of the search started over, as the
  /// rooms changed under it: it takes the place of the pages before it.
  final bool restarted;

  const GlobalMessageSearchPage({
    required this.results,
    this.cursor,
    this.searchedStoredMessages = false,
    this.skippedEncryptedRooms = false,
    this.restarted = false,
  });

  factory GlobalMessageSearchPage.fromJson(JsonMap json) {
    return GlobalMessageSearchPage(
      results: json.list('results', GlobalMessageSearchResult.fromJson),
      cursor: json.stringOrNull('cursor'),
      searchedStoredMessages: json.boolean('searchedStoredMessages'),
      skippedEncryptedRooms: json.boolean('skippedEncryptedRooms'),
      restarted: json.boolean('restarted'),
    );
  }
}
