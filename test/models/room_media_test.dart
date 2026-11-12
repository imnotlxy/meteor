import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_media.dart';

RoomMediaHistoryItem _item(String eventId, DateTime timestamp) {
  return RoomMediaHistoryItem(
    eventId: eventId,
    kind: RoomMediaKind.image,
    source: 'mxc://test/$eventId',
    fileName: '$eventId.png',
    timestamp: timestamp,
  );
}

void main() {
  group('RoomMediaHistoryPage.fromJson', () {
    test('decodes images and videos', () {
      final page = RoomMediaHistoryPage.fromJson({
        'items': [
          {
            'eventId': r'$video',
            'kind': 'video',
            'source': '"mxc://test/video"',
            'thumbnailSource': '"mxc://test/video-thumb"',
            'blurhash': 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
            'width': 1280,
            'height': 720,
            'durationMillis': 83500,
            'fileName': 'clip.mp4',
            'mimeType': 'video/mp4',
            'size': 4096,
            'isSpoiler': true,
            'spoilerReason': 'plot',
            'isMe': true,
            'timestampMillis': 1700000000000,
          },
          {
            'eventId': r'$image',
            'kind': 'image',
            'source': '"mxc://test/image"',
            'thumbnailSource': null,
            'blurhash': null,
            'width': null,
            'height': null,
            'durationMillis': null,
            'fileName': 'cat.png',
            'mimeType': null,
            'size': null,
            'isSpoiler': false,
            'spoilerReason': null,
            'isMe': false,
            'timestampMillis': 1690000000000,
          },
        ],
        'nextToken': 't42',
      });

      expect(page.nextToken, 't42');
      final [video, image] = page.items;
      expect(video.eventId, r'$video');
      expect(video.kind, RoomMediaKind.video);
      expect(video.thumbnailSource, '"mxc://test/video-thumb"');
      expect(video.duration, const Duration(milliseconds: 83500));
      expect(video.fileName, 'clip.mp4');
      expect(video.mimeType, 'video/mp4');
      expect(video.size, 4096);
      expect(video.isSpoiler, isTrue);
      expect(video.spoilerReason, 'plot');
      expect(video.isMe, isTrue);
      expect(
        video.timestamp,
        DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      expect(image.kind, RoomMediaKind.image);
      expect(image.duration, isNull);
      expect(image.thumbnailSource, isNull);
      expect(image.isSpoiler, isFalse);
      expect(image.isMe, isFalse);
    });

    test('a missing next token marks the start of the room', () {
      final page = RoomMediaHistoryPage.fromJson({
        'items': <Object?>[],
        'nextToken': null,
      });

      expect(page.items, isEmpty);
      expect(page.nextToken, isNull);
    });

    test('image items convert to gallery items', () {
      final item = RoomMediaHistoryItem(
        eventId: r'$image',
        kind: RoomMediaKind.image,
        source: 'mxc://test/image',
        thumbnailSource: 'mxc://test/thumb',
        blurhash: 'hash',
        width: 10,
        height: 20,
        fileName: 'image.png',
        isSpoiler: true,
        timestamp: DateTime(2026, 3, 4),
      );

      final galleryItem = item.toGalleryItem();

      expect(galleryItem.messageId, r'$image');
      expect(galleryItem.imageSource, 'mxc://test/image');
      expect(galleryItem.imageThumbnailSource, 'mxc://test/thumb');
      expect(galleryItem.imageBlurhash, 'hash');
      expect(galleryItem.imageWidth, 10);
      expect(galleryItem.imageHeight, 20);
      expect(galleryItem.isSpoiler, isTrue);
      expect(galleryItem.timestamp, DateTime(2026, 3, 4));
    });
  });

  group('groupRoomMediaByMonth', () {
    test('groups by local month, newest month first', () {
      final groups = groupRoomMediaByMonth([
        _item('a', DateTime(2026, 10, 30)),
        _item('b', DateTime(2026, 10, 1)),
        _item('c', DateTime(2026, 9, 15)),
        _item('d', DateTime(2025, 12, 31)),
        _item('e', DateTime(2025, 1, 1)),
      ]);

      expect(groups.map((group) => group.month), [
        DateTime(2026, 10),
        DateTime(2026, 9),
        DateTime(2025, 12),
        DateTime(2025, 1),
      ]);
      expect(groups.first.items.map((item) => item.eventId), ['a', 'b']);
    });

    test('merges a month split across pages and keeps item order', () {
      final groups = groupRoomMediaByMonth([
        _item('a', DateTime(2026, 10, 20)),
        _item('b', DateTime(2026, 9, 20)),
        _item('c', DateTime(2026, 10, 10)),
      ]);

      expect(groups, hasLength(2));
      expect(groups.first.items.map((item) => item.eventId), ['a', 'c']);
    });

    test('yields no groups for no media', () {
      expect(groupRoomMediaByMonth(const []), isEmpty);
    });
  });

  group('GlobalMessageSearchPage.fromJson', () {
    test('tells a search that started over', () {
      final page = GlobalMessageSearchPage.fromJson({
        'results': <Object>[],
        'cursor': '3',
        'searchedStoredMessages': false,
        'skippedEncryptedRooms': false,
        'restarted': true,
      });

      expect(page.restarted, isTrue);
      expect(page.cursor, '3');
    });
  });
}
