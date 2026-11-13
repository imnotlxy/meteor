import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/video_thumbnail.dart';

import '../../support/silent_native.dart';
import '../../support/test_settings.dart';
import '../../support/media_previews.dart';

const _roomId = '!search:test';
const _stillSource = '{"url":"mxc://test/still"}';

ChatMessage _message(
  String id, {
  String body = '',
  ChatMessageVideo? video,
  String? imageSource,
  bool isSpoiler = false,
}) => ChatMessage(
  id: id,
  eventId: id,
  senderId: '@alice:test',
  senderName: 'Alice',
  body: body,
  content: switch ((video, imageSource)) {
    (final video?, _) => VideoContent(
      ChatMediaFile(source: '{"url":"mxc://test/$id"}', name: 'clip.mp4'),
      video,
      spoiler: isSpoiler ? const ChatSpoiler() : null,
    ),
    (null, final imageSource?) => ImageContent(
      ChatImage(source: imageSource),
      spoiler: isSpoiler ? const ChatSpoiler() : null,
    ),
    (null, null) => TextContent.text,
  },
  timestamp: DateTime(2026, 10, 30, 12),
);

Finder _resultTile(String text) => find.ancestor(
  of: find.text(text, findRichText: true),
  matching: find.byType(ListTile),
);

void main() {
  showMediaPreviews();
  useSilentNative();
  late List<(String, String?)> imageRequests;
  late Future<Uint8List?> Function({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
    required bool original,
    required bool animated,
    required bool refetch,
  })
  originalFetcher;

  setUp(() {
    imageRequests = [];
    originalFetcher = MessageImageRepository.instance.fetcher;
    MessageImageRepository.instance.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
          required animated,
          required refetch,
        }) async {
          imageRequests.add((imageSource, imageThumbnailSource));
          return null;
        };
  });

  tearDown(() {
    MessageImageRepository.instance.fetcher = originalFetcher;
    MediaByteCache.instance.clear();
  });

  Future<void> showResults(
    WidgetTester tester,
    List<ChatMessage> results,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: RoomMessageSearchPage(
            roomId: _roomId,
            searchMessages:
                ({
                  required roomId,
                  required query,
                  required filter,
                  anchorMessageId,
                  required limit,
                  required searchBackwardsLimit,
                  bool useServerSearch = false,
                  bool useLocalIndex = false,
                  String? serverNextBatch,
                }) async => MessageSearchPage(
                  messages: anchorMessageId == null ? results : const [],
                  reachedStart: true,
                ),
            cancelSearch: (roomId) async {},
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'clip');
    await tester.pumpAndSettle(const Duration(milliseconds: 300));
  }

  testWidgets('a video shows its still frame with a play mark and duration', (
    tester,
  ) async {
    await showResults(tester, [
      _message(
        r'$video',
        video: const ChatMessageVideo(
          thumbnailSource: _stillSource,
          duration: Duration(minutes: 1, seconds: 23),
        ),
      ),
    ]);

    final tile = _resultTile('Video · 1:23');
    expect(tile, findsOneWidget);
    expect(find.text('File: clip.mp4', findRichText: true), findsNothing);
    final thumbnail = tester.widget<VideoThumbnail>(
      find.descendant(of: tile, matching: find.byType(VideoThumbnail)),
    );
    expect(thumbnail.thumbnailSource, _stillSource);
    expect(
      find.descendant(of: tile, matching: find.byType(VideoBadge)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: tile, matching: find.byType(VideoPlaceholder)),
      findsNothing,
    );
    expect(imageRequests, [(_stillSource, null)]);
  });

  testWidgets(
    'a video without a still frame shows a placeholder and its name',
    (tester) async {
      await showResults(tester, [
        _message(
          r'$video',
          video: const ChatMessageVideo(duration: Duration(seconds: 5)),
        ),
      ]);

      final tile = _resultTile('Video: clip.mp4');
      expect(tile, findsOneWidget);
      expect(
        find.descendant(of: tile, matching: find.byType(VideoPlaceholder)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tile, matching: find.byType(VideoBadge)),
        findsNothing,
      );
      expect(imageRequests, isEmpty);
    },
  );

  testWidgets('a spoiler video keeps its still frame hidden', (tester) async {
    await showResults(tester, [
      _message(
        r'$video',
        isSpoiler: true,
        video: const ChatMessageVideo(
          thumbnailSource: _stillSource,
          blurhash: 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
        ),
      ),
    ]);

    final tile = _resultTile('Video: clip.mp4');
    final placeholder = tester.widget<VideoPlaceholder>(
      find.descendant(of: tile, matching: find.byType(VideoPlaceholder)),
    );
    expect(placeholder.blurhash, isNull);
    expect(imageRequests, isEmpty);
  });

  testWidgets('a captioned video shows its caption next to the still frame', (
    tester,
  ) async {
    await showResults(tester, [
      _message(
        r'$video',
        body: 'clip of the launch',
        video: const ChatMessageVideo(thumbnailSource: _stillSource),
      ),
    ]);

    final tile = _resultTile('clip of the launch');
    expect(
      find.descendant(of: tile, matching: find.byType(VideoBadge)),
      findsOneWidget,
    );
  });

  testWidgets('an image shows its picture the same way', (tester) async {
    await showResults(tester, [
      _message(r'$image', imageSource: '{"url":"mxc://test/photo"}'),
    ]);

    final tile = _resultTile('Image');
    final preview = tester.widget<MessageImagePreview>(
      find.descendant(of: tile, matching: find.byType(MessageImagePreview)),
    );
    expect(preview.imageSource, '{"url":"mxc://test/photo"}');
    expect(preview.width, preview.height);
    expect(
      find.descendant(of: tile, matching: find.byType(VideoBadge)),
      findsNothing,
    );
  });

  test('decodes the video of a message', () {
    final message = ChatMessage.fromJson({
      'id': 'id',
      'content': {
        'kind': 'video',
        'file': {'source': '{"url":"mxc://test/clip"}', 'name': 'clip.mp4'},
        'video': {
          'thumbnailSource': _stillSource,
          'blurhash': null,
          'durationMillis': 83000,
          'loops': false,
        },
      },
      'senderId': '@alice:test',
      'senderName': 'Alice',
      'body': '',
      'timestampMillis': 0,
      'isMe': false,
      'isHighlighted': false,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'canReact': false,
      'isEdited': false,
      'reactions': <Object>[],
      'readReceipts': <Object>[],
    });

    final content = message.content as VideoContent;
    expect(content.file.name, 'clip.mp4');
    expect(content.video.thumbnailSource, _stillSource);
    expect(content.video.blurhash, isNull);
    expect(content.video.duration, const Duration(seconds: 83));
  });

  test('voice messages are their own kind, sent by name', () {
    expect(
      const MessageSearchFilter(
        kinds: {MessageContentKind.voice, MessageContentKind.file},
      ).toJson()['kinds'],
      ['file', 'voice'],
    );
  });
}
