import 'package:meteor/models/generated/messages.g.dart';

export 'package:meteor/models/generated/messages.g.dart'
    show
        GlobalMessageSearchPage,
        GlobalMessageSearchResult,
        MessageSearchPage,
        RoomMediaHistoryItem,
        RoomMediaHistoryPage,
        RoomMediaItem,
        RoomMediaKind,
        RoomMediaPage,
        RoomMediaPageDirection,
        SearchIndexCoverage;

/// What the user interface asks of a [RoomMediaHistoryItem].
extension RoomMediaHistoryItemReading on RoomMediaHistoryItem {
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
