import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/widgets/media_preview_gate.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';

const _publicRoom = '!public:localhost';
const _privateRoom = '!private:localhost';
const _unlistedRoom = '!unlisted:localhost';

ChatMessage _image(String id, {bool isMe = false}) => ChatMessage(
  id: id,
  senderId: isMe ? '@me:localhost' : '@other:localhost',
  senderName: isMe ? 'Me' : 'Other',
  body: '',
  isMe: isMe,
  content: ImageContent(
    ChatImage(
      source: '{"url":"mxc://localhost/$id"}',
      thumbnailSource: '{"url":"mxc://localhost/$id-thumb"}',
      mimeType: 'image/png',
      size: 4096,
      width: 240,
      height: 180,
    ),
  ),
  timestamp: DateTime(2026),
);

ChatMessage _video(String id) => ChatMessage(
  id: id,
  senderId: '@other:localhost',
  senderName: 'Other',
  body: '',
  content: VideoContent(
    ChatMediaFile(
      source: 'mxc://localhost/$id',
      name: '$id.mp4',
      mimeType: 'video/mp4',
      size: 2048,
    ),
    ChatMessageVideo(
      thumbnailSource: '{"url":"mxc://localhost/$id-still"}',
      duration: const Duration(seconds: 12),
      width: 1280,
      height: 720,
    ),
  ),
  timestamp: DateTime(2026),
);

Widget _app(List<Widget> children) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: appLocalizationsDelegates,
  supportedLocales: appSupportedLocales,
  home: Scaffold(
    body: ListView(
      children: [
        for (final child in children)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: child),
      ],
    ),
  ),
);

void main() {
  final policy = MediaPreviewPolicy.instance;
  final repository = MessageImageRepository.instance;
  final originalFetcher = repository.fetcher;
  late List<String> fetched;

  setUp(() {
    MediaByteCache.instance.clear();
    fetched = [];
    repository.fetcher =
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
          fetched.add(imageThumbnailSource ?? imageSource);
          return null;
        };
  });

  tearDown(() {
    repository.fetcher = originalFetcher;
    policy.clear();
  });

  /// What Rust sends with the rows under "private rooms only".
  void privateRoomsOnly() {
    policy.config.value = const MediaPreviewConfig(
      mediaPreviews: MediaPreviewMode.private,
    );
    policy.takeRooms(const [
      RoomSummary(id: _publicRoom, name: 'Public', showsMediaPreviews: false),
      RoomSummary(id: _privateRoom, name: 'Private'),
    ]);
  }

  Finder showImage() => find.text('Show image');

  testWidgets('with previews always on, an image shows and loads', (
    tester,
  ) async {
    policy.config.value = const MediaPreviewConfig();
    await tester.pumpWidget(
      _app([
        imageMessageContentForTesting(
          roomId: _unlistedRoom,
          message: _image('a'),
        ),
      ]),
    );
    await tester.pump();

    expect(showImage(), findsNothing);
    expect(fetched, hasLength(1));
  });

  testWidgets(
    'in a public room under private rooms only, an image waits for a tap '
    'before anything loads, and the tap shows only that image',
    (tester) async {
      privateRoomsOnly();
      await tester.pumpWidget(
        _app([
          imageMessageContentForTesting(
            roomId: _publicRoom,
            message: _image('first'),
          ),
          imageMessageContentForTesting(
            roomId: _publicRoom,
            message: _image('second'),
          ),
        ]),
      );
      await tester.pump();

      expect(showImage(), findsNWidgets(2));
      expect(fetched, isEmpty);

      await tester.tap(showImage().first);
      await tester.pump();

      expect(showImage(), findsOneWidget);
      expect(fetched, ['{"url":"mxc://localhost/first-thumb"}']);
    },
  );

  testWidgets('in a private room under private rooms only, an image shows', (
    tester,
  ) async {
    privateRoomsOnly();
    await tester.pumpWidget(
      _app([
        imageMessageContentForTesting(
          roomId: _privateRoom,
          message: _image('a'),
        ),
      ]),
    );
    await tester.pump();

    expect(showImage(), findsNothing);
    expect(fetched, hasLength(1));
  });

  testWidgets('with previews off, others\' media waits but the user\'s own '
      'shows', (tester) async {
    policy.config.value = const MediaPreviewConfig(
      mediaPreviews: MediaPreviewMode.off,
    );
    policy.takeRooms(const [
      RoomSummary(id: _privateRoom, name: 'Private', showsMediaPreviews: false),
    ]);
    await tester.pumpWidget(
      _app([
        imageMessageContentForTesting(
          roomId: _privateRoom,
          message: _image('mine', isMe: true),
        ),
        imageMessageContentForTesting(
          roomId: _privateRoom,
          message: _image('theirs'),
        ),
        videoMessageContentForTesting(
          roomId: _privateRoom,
          message: _video('clip'),
        ),
      ]),
    );
    await tester.pump();

    expect(showImage(), findsOneWidget);
    expect(find.text('Show video'), findsOneWidget);
    expect(find.byTooltip('Download clip.mp4'), findsNothing);
    expect(fetched, ['{"url":"mxc://localhost/mine-thumb"}']);

    await tester.tap(find.text('Show video'));
    await tester.pump();

    expect(find.byTooltip('Download clip.mp4'), findsOneWidget);
    expect(fetched, contains('{"url":"mxc://localhost/clip-still"}'));
  });

  testWidgets('a change of the settings shows at once', (tester) async {
    privateRoomsOnly();
    await tester.pumpWidget(
      _app([
        imageMessageContentForTesting(
          roomId: _publicRoom,
          message: _image('a'),
        ),
      ]),
    );
    await tester.pump();
    expect(showImage(), findsOneWidget);

    policy.takeRooms(const [RoomSummary(id: _publicRoom, name: 'Public')]);
    await tester.pump();

    expect(showImage(), findsNothing);
    expect(fetched, hasLength(1));
  });

  group('a room the list does not have', () {
    for (final (mode, shows) in [
      (null, false),
      (MediaPreviewMode.on, true),
      (MediaPreviewMode.private, false),
      (MediaPreviewMode.off, false),
    ]) {
      test('goes by the account\'s setting alone: $mode', () {
        policy.config.value = mode == null
            ? null
            : MediaPreviewConfig(mediaPreviews: mode);
        expect(policy.showsIn(_unlistedRoom), shows);
      });
    }
  });

  testWidgets('a placeholder that does not reveal on tap stays hidden', (
    tester,
  ) async {
    privateRoomsOnly();
    var built = 0;
    await tester.pumpWidget(
      _app([
        MediaPreviewGate(
          roomId: _publicRoom,
          messageId: 'a',
          isOwn: false,
          kind: HiddenMediaKind.image,
          width: 48,
          height: 48,
          revealsOnTap: false,
          builder: (context) {
            built++;
            return const SizedBox.square(dimension: 48);
          },
        ),
      ]),
    );

    expect(find.bySemanticsLabel('Media hidden'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Media hidden'));
    await tester.pump();

    expect(find.bySemanticsLabel('Media hidden'), findsOneWidget);
    expect(built, 0);
  });
}
