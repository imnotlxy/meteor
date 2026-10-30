import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/mxc_image.dart';

void main() {
  Future<void> pumpTile(WidgetTester tester, RoomSummary room) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Scaffold(
          body: RoomTile(room: room, onPinToggle: () {}, onTap: () {}),
        ),
      ),
    );
  }

  for (final isInvited in [false, true]) {
    testWidgets('ink uses the rounded tile shape (invited: $isInvited)', (
      tester,
    ) async {
      await pumpTile(
        tester,
        RoomSummary(id: '!r:localhost', name: 'Room', isInvited: isInvited),
      );

      final inkWell = tester.widget<InkWell>(find.byType(InkWell).first);
      expect(inkWell.customBorder, roomTileShape);
      final inkMaterial = tester.widget<Material>(
        find
            .ancestor(
              of: find.byWidget(inkWell),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(inkMaterial.shape, roomTileShape);
      expect(inkMaterial.clipBehavior, Clip.antiAlias);
    });
  }

  group('last message preview', () {
    final imageRequests = <String>[];

    setUp(() {
      imageRequests.clear();
      MessageImageRepository.instance.fetcher =
          ({
            required roomId,
            required imageSource,
            required imageThumbnailSource,
            required width,
            required height,
            required original,
          }) async {
            imageRequests.add(imageSource);
            return null;
          };
      MxcImageCache.instance.fetcher = (url, extent, original) async => null;
    });

    RoomSummary roomWith(MessagePreview preview, {int unreadCount = 0}) =>
        RoomSummary(
          id: '!r:localhost',
          name: 'Room',
          unreadCount: unreadCount,
          lastMessage: RoomMessageBrief(
            preview: preview,
            timestamp: DateTime(2026, 10, 29),
            senderId: '@bob:localhost',
            senderName: 'Bob',
          ),
        );

    MessagePreview image({String? caption, bool isSpoiler = false}) =>
        MessagePreview(
          type: MessagePreviewType.image,
          caption: caption,
          thumbnail: PreviewThumbnail(
            source: '{"url":"mxc://localhost/$caption"}',
            isSpoiler: isSpoiler,
          ),
        );

    // The tile's day-rollover timer is a process-wide singleton; creating it
    // on the real clock keeps it out of the fake clock's pending timers.
    Future<void> pumpPreviewTile(WidgetTester tester, RoomSummary room) =>
        tester.runAsync(() => pumpTile(tester, room));

    testWidgets('a draft replaces the last message, prefixed in the error '
        'color', (tester) async {
      await pumpPreviewTile(
        tester,
        RoomSummary(
          id: '!r:localhost',
          name: 'Room',
          lastMessage: RoomMessageBrief(
            preview: const MessagePreview(
              type: MessagePreviewType.text,
              body: 'old',
            ),
            timestamp: DateTime(2026, 10, 29),
            senderId: '@bob:localhost',
            senderName: 'Bob',
          ),
          draftPreview: 'see you',
        ),
      );

      final preview = tester
          .widgetList<RichText>(find.byType(RichText))
          .firstWhere((text) => text.text.toPlainText().startsWith('Draft: '));
      expect(preview.text.toPlainText(), 'Draft: see you');
      TextSpan? prefix;
      preview.text.visitChildren((span) {
        if (span is TextSpan && span.text == 'Draft: ') prefix = span;
        return prefix == null;
      });
      final colorScheme = Theme.of(tester.element(find.byType(RoomTile)))
          .colorScheme;
      expect(prefix?.style?.color, colorScheme.error);
      expect(find.textContaining('Bob: '), findsNothing);
    });

    String previewText(WidgetTester tester) => tester
        .widgetList<RichText>(find.byType(RichText))
        .map((text) => text.text.toPlainText())
        .firstWhere((text) => text.startsWith('Bob: '));

    testWidgets('puts a thumbnail before the caption', (tester) async {
      await pumpPreviewTile(tester, roomWith(image(caption: 'Sunset')));

      expect(find.byType(MessageImagePreview), findsOneWidget);
      expect(find.byType(ImageFiltered), findsNothing);
      expect(previewText(tester), contains('Sunset'));
      expect(imageRequests, ['{"url":"mxc://localhost/Sunset"}']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('names uncaptioned images and blurs spoilers', (tester) async {
      await pumpPreviewTile(tester, roomWith(image(isSpoiler: true)));

      expect(find.byType(MessageImagePreview), findsOneWidget);
      expect(find.byType(ImageFiltered), findsOneWidget);
      expect(previewText(tester), contains('Image'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('draws custom emoticons inline', (tester) async {
      await pumpPreviewTile(
        tester,
        roomWith(
          const MessagePreview.text(
            'Party :party:',
            spans: [
              PreviewTextSpan.text('Party '),
              PreviewTextSpan.emoticon(
                url: 'mxc://localhost/party',
                shortcode: ':party:',
              ),
            ],
          ),
        ),
      );

      final emoticon = tester.widget<MxcImage>(find.byType(MxcImage));
      expect(emoticon.url, 'mxc://localhost/party');
    });

    testWidgets('media previews keep the tile height', (tester) async {
      await pumpPreviewTile(
        tester,
        roomWith(const MessagePreview.text('hello')),
      );
      final textHeight = tester.getSize(find.byType(RoomTile)).height;

      for (final preview in [
        image(caption: 'Sunset'),
        const MessagePreview.text(
          ':party:',
          spans: [
            PreviewTextSpan.emoticon(
              url: 'mxc://localhost/party',
              shortcode: ':party:',
            ),
          ],
        ),
      ]) {
        await pumpPreviewTile(tester, roomWith(preview, unreadCount: 3));
        expect(tester.getSize(find.byType(RoomTile)).height, textHeight);
      }
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('formatRoomListTimestamp', () {
    final today = DateTime(2026, 10, 29);
    final en = lookupAppLocalizations(const Locale('en'));
    final zh = lookupAppLocalizations(
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    test('formats relative to today in English', () {
      expect(
        formatRoomListTimestamp(DateTime(2026, 10, 29, 9, 5), today, en),
        '09:05',
      );
      expect(
        formatRoomListTimestamp(DateTime(2026, 10, 28), today, en),
        'Yesterday',
      );
      expect(formatRoomListTimestamp(DateTime(2026, 10, 26), today, en), 'Mon');
      expect(formatRoomListTimestamp(DateTime(2026, 3, 7), today, en), '3/7');
      expect(
        formatRoomListTimestamp(DateTime(2025, 3, 7), today, en),
        '3/7/2025',
      );
    });

    test('formats relative to today in Chinese', () {
      expect(formatRoomListTimestamp(DateTime(2026, 10, 28), today, zh), '昨天');
      expect(formatRoomListTimestamp(DateTime(2026, 10, 26), today, zh), '周一');
      expect(
        formatRoomListTimestamp(DateTime(2025, 3, 7), today, zh),
        '2025/3/7',
      );
    });
  });

  group('notification mode marker', () {
    RoomSummary roomWith(RoomNotificationMode mode) => RoomSummary(
      id: '!room:localhost',
      name: 'Room',
      notificationMode: mode,
    );

    testWidgets('marks muted rooms with a crossed-out bell', (tester) async {
      await pumpTile(tester, roomWith(RoomNotificationMode.mute));

      final marker = tester.widget<Icon>(
        find.byIcon(Icons.notifications_off_outlined),
      );
      expect(marker.semanticLabel, 'Muted');
      expect(find.byIcon(Icons.notifications_paused_outlined), findsNothing);
    });

    testWidgets('marks mentions-only rooms apart from muted ones', (
      tester,
    ) async {
      await pumpTile(tester, roomWith(RoomNotificationMode.mentionsOnly));

      final marker = tester.widget<Icon>(
        find.byIcon(Icons.notifications_paused_outlined),
      );
      expect(marker.semanticLabel, 'Mentions only');
      expect(find.byIcon(Icons.notifications_off_outlined), findsNothing);
    });

    testWidgets('does not mark rooms that notify for all messages', (
      tester,
    ) async {
      await pumpTile(tester, roomWith(RoomNotificationMode.allMessages));

      expect(find.byIcon(Icons.notifications_off_outlined), findsNothing);
      expect(find.byIcon(Icons.notifications_paused_outlined), findsNothing);
    });
  });
}
