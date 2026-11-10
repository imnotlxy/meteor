import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/typing_store.dart';
import 'package:meteor/widgets/animated_ellipsis.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/mxc_image.dart';

import '../../support/fake_native.dart';

void main() {
  Future<void> pumpTile(WidgetTester tester, RoomSummary room) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Scaffold(
          body: RoomTile(
            room: room,
            actions: RoomTileActions(onPinToggle: () {}, onTap: () {}),
          ),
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
    // Thumbnails stay loading unless a test lets the download fail.
    var imageFetch = Completer<Uint8List?>();

    setUp(() {
      imageRequests.clear();
      imageFetch = Completer<Uint8List?>();
      // A failed fetch is backed off, so an earlier test's request for the
      // same image would suppress this one's.
      MediaByteCache.instance.clear();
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
          }) {
            imageRequests.add(imageSource);
            return imageFetch.future;
          };
      MxcImageCache.instance.fetcher = (
        url,
        extent, {
        required original,
        required refetch,
      }) async => null;
    });

    RoomSummary roomWith(
      MessagePreview preview, {
      int unreadCount = 0,
      bool awaitsKey = false,
    }) => RoomSummary(
      id: '!r:localhost',
      name: 'Room',
      unreadCount: unreadCount,
      lastMessage: RoomMessageBrief(
        preview: preview,
        timestamp: DateTime(2026, 10, 29),
        senderId: '@bob:localhost',
        senderName: 'Bob',
        awaitsKey: awaitsKey,
      ),
    );

    MessagePreview media(
      MessagePreviewType type, {
      String? caption,
      String? body,
      bool isSpoiler = false,
      bool hasThumbnail = true,
    }) => MessagePreview(
      type: type,
      caption: caption,
      body: body,
      thumbnail: hasThumbnail
          ? PreviewThumbnail(
              source: '{"url":"mxc://localhost/$caption"}',
              isSpoiler: isSpoiler,
            )
          : null,
    );

    MessagePreview image({String? caption, bool isSpoiler = false}) =>
        media(MessagePreviewType.image, caption: caption, isSpoiler: isSpoiler);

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
      expect(prefix?.style?.color, colorScheme.primary);
      expect(find.textContaining('Bob: '), findsNothing);
    });

    String previewText(WidgetTester tester) => tester
        .widgetList<RichText>(find.byType(RichText))
        .map((text) => text.text.toPlainText())
        .firstWhere((text) => text.startsWith('Bob: '));

    // The tile merges its semantics, so the thumbnail's label is read as a
    // line of its own right after the sender.
    RegExp readsMedia(String label) => RegExp('Bob: \\n$label(\\n|\$)');

    testWidgets('a message whose key may be on the way reads as nothing yet', (
      tester,
    ) async {
      await pumpPreviewTile(
        tester,
        roomWith(
          const MessagePreview(type: MessagePreviewType.unableToDecrypt),
          awaitsKey: true,
        ),
      );

      expect(previewText(tester), 'Bob: ');
    });

    testWidgets('puts a thumbnail before the caption', (tester) async {
      await pumpPreviewTile(tester, roomWith(image(caption: 'Sunset')));

      expect(find.byType(MessageImagePreview), findsOneWidget);
      expect(find.byType(ImageFiltered), findsNothing);
      expect(previewText(tester), contains('Sunset'));
      expect(imageRequests, ['{"url":"mxc://localhost/Sunset"}']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('blurs spoiler thumbnails', (tester) async {
      await pumpPreviewTile(tester, roomWith(image(isSpoiler: true)));

      expect(find.byType(MessageImagePreview), findsOneWidget);
      expect(find.byType(ImageFiltered), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a thumbnail replaces the media type in text but not for '
        'screen readers', (tester) async {
      final semantics = tester.ensureSemantics();
      for (final (preview, label) in [
        (image(), 'Image'),
        (media(MessagePreviewType.video), 'Video'),
        (media(MessagePreviewType.sticker), 'Sticker'),
      ]) {
        await pumpPreviewTile(tester, roomWith(preview));

        expect(previewText(tester), 'Bob: \uFFFC');
        expect(find.bySemanticsLabel(readsMedia(label)), findsOneWidget);
      }
      semantics.dispose();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a thumbnail is followed by only the caption or sticker '
        'description', (tester) async {
      final semantics = tester.ensureSemantics();
      for (final (preview, text, label) in [
        (image(caption: 'Sunset'), 'Sunset', 'Image'),
        (media(MessagePreviewType.video, caption: 'Waves'), 'Waves', 'Video'),
        (
          media(MessagePreviewType.sticker, body: 'Thumbs up'),
          'Thumbs up',
          'Sticker',
        ),
      ]) {
        await pumpPreviewTile(tester, roomWith(preview));

        expect(previewText(tester), 'Bob: \uFFFC$text');
        expect(find.bySemanticsLabel(readsMedia(label)), findsOneWidget);
      }
      semantics.dispose();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('names the media in text when there is no thumbnail', (
      tester,
    ) async {
      await pumpPreviewTile(
        tester,
        roomWith(media(MessagePreviewType.image, hasThumbnail: false)),
      );

      expect(find.byType(MessageImagePreview), findsNothing);
      expect(previewText(tester), 'Bob: Image');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('names the media in text once its thumbnail fails to load', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpPreviewTile(
        tester,
        roomWith(media(MessagePreviewType.sticker, body: 'Thumbs up')),
      );
      expect(previewText(tester), 'Bob: \uFFFCThumbs up');

      await tester.runAsync(() async {
        imageFetch.complete(null);
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pump();

      expect(find.byType(MessageImagePreview), findsOneWidget);
      expect(previewText(tester), 'Bob: \uFFFCThumbs up Sticker');
      expect(find.bySemanticsLabel(readsMedia('Sticker')), findsNothing);
      semantics.dispose();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('names the media in text once its thumbnail fails to decode', (
      tester,
    ) async {
      await pumpPreviewTile(tester, roomWith(image()));
      expect(previewText(tester), 'Bob: \uFFFC');

      await tester.runAsync(() async {
        imageFetch.complete(Uint8List.fromList([1, 2, 3]));
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pump();
      // The engine reports the broken bytes asynchronously.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      await tester.pump();

      expect(previewText(tester), 'Bob: \uFFFCImage');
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

    void useFakePresence() {
      MeteorNative.instanceForTesting = FakeNative(
        responses: {'user_presences': const <Object?>[]},
      );
      addTearDown(() => MeteorNative.instanceForTesting = null);
    }

    RoomSummary directRoom({required int activeMembersCount}) => RoomSummary(
      id: '!r:localhost',
      name: 'Bob',
      isDirect: true,
      directUserId: '@bob:localhost',
      activeMembersCount: activeMembersCount,
      lastMessage: RoomMessageBrief(
        preview: const MessagePreview.text('hello'),
        timestamp: DateTime(2026, 10, 29),
        senderId: '@bob:localhost',
        senderName: 'Bob',
      ),
    );

    testWidgets('a one-to-one chat leaves the partner off the preview', (
      tester,
    ) async {
      useFakePresence();
      await pumpPreviewTile(tester, directRoom(activeMembersCount: 2));

      expect(find.text('hello', findRichText: true), findsOne);
    });

    testWidgets('a direct chat with a third member names the sender', (
      tester,
    ) async {
      useFakePresence();
      await pumpPreviewTile(tester, directRoom(activeMembersCount: 3));

      expect(find.text('Bob: hello', findRichText: true), findsOne);
    });

    RoomSummary reactedRoom({
      bool isDirect = false,
      String key = '👍',
      String? shortcode,
    }) => RoomSummary(
      id: '!r:localhost',
      name: isDirect ? 'Bob' : 'Room',
      isDirect: isDirect,
      directUserId: isDirect ? '@bob:localhost' : null,
      activeMembersCount: isDirect ? 2 : 3,
      lastMessage: RoomMessageBrief(
        preview: MessagePreview(
          type: MessagePreviewType.reaction,
          reactionKey: key,
          reactionShortcode: shortcode,
          reactedMessage: const MessagePreview.text('see you at 8'),
        ),
        timestamp: DateTime(2026, 10, 29),
        senderId: '@bob:localhost',
        senderName: 'Bob',
      ),
    );

    testWidgets('a reaction names who reacted in its sentence, not as a '
        'prefix', (tester) async {
      await pumpPreviewTile(tester, reactedRoom());

      expect(
        find.text(
          'Bob reacted with 👍 to your message "see you at 8"',
          findRichText: true,
        ),
        findsOne,
      );
      expect(find.textContaining('Bob: ', findRichText: true), findsNothing);
    });

    testWidgets('a reaction in a one-to-one chat names nobody', (tester) async {
      useFakePresence();
      await pumpPreviewTile(tester, reactedRoom(isDirect: true));

      expect(
        find.text(
          'Reacted with 👍 to your message "see you at 8"',
          findRichText: true,
        ),
        findsOne,
      );
    });

    testWidgets('a custom image reaction is drawn inside the sentence', (
      tester,
    ) async {
      await pumpPreviewTile(
        tester,
        reactedRoom(key: 'mxc://localhost/party', shortcode: ':party:'),
      );

      final image = tester.widget<MxcImage>(find.byType(MxcImage));
      expect(image.url, 'mxc://localhost/party');
      expect(image.semanticLabel, ':party:');
      expect(
        find.text(
          'Bob reacted with ￼ to your message "see you at 8"',
          findRichText: true,
        ),
        findsOne,
      );
    });

    testWidgets('a custom image reaction that cannot be fetched shows its '
        'shortcode', (tester) async {
      await pumpPreviewTile(
        tester,
        reactedRoom(key: 'mxc://localhost/party', shortcode: ':party:'),
      );
      await tester.pumpAndSettle();

      expect(find.text(':party:'), findsOne);
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
    });

    testWidgets('a custom image reaction that cannot be decoded shows its '
        'shortcode', (tester) async {
      MxcImageCache.instance.fetcher = (
        url,
        extent, {
        required original,
        required refetch,
      }) async => Uint8List.fromList([1, 2, 3]);
      await pumpPreviewTile(
        tester,
        reactedRoom(key: 'mxc://localhost/undecodable', shortcode: ':party:'),
      );
      await tester.pumpAndSettle();

      expect(find.text(':party:'), findsOne);
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
    });

    testWidgets('an emote names its sender as the action, not as a prefix', (
      tester,
    ) async {
      await pumpPreviewTile(
        tester,
        roomWith(const MessagePreview.text('waves', isEmote: true)),
      );

      expect(find.text('* Bob waves', findRichText: true), findsOne);
      expect(find.textContaining('Bob: ', findRichText: true), findsNothing);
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
    // In the app the localizations delegates load the date symbols; these
    // tests pump no widget, so they must not rely on an earlier test having
    // pumped one.
    setUpAll(initializeDateFormatting);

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

  testWidgets('the context menu reports the room', (tester) async {
    var reports = 0;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Scaffold(
          body: RoomTile(
            room: const RoomSummary(id: '!room:localhost', name: 'Room'),
            actions: RoomTileActions(
              onPinToggle: () {},
              onTap: () {},
              onLeaveRoom: () {},
              onReportRoom: () => reports++,
            ),
          ),
        ),
      ),
    );

    await tester.longPress(find.text('Room'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Report room'));
    await tester.pumpAndSettle();

    expect(reports, 1);
  });

  group('typing', () {
    const roomId = '!typing:localhost';
    final room = RoomSummary(
      id: roomId,
      name: 'Room',
      lastMessage: RoomMessageBrief(
        preview: const MessagePreview(
          type: MessagePreviewType.text,
          body: 'hello',
        ),
        timestamp: DateTime(2026, 10, 29),
        senderId: '@bob:localhost',
        senderName: 'Bob',
      ),
    );

    TypingUser user(String name) =>
        TypingUser(userId: '@$name:localhost', displayName: name);

    void typing(List<TypingUser> users, {String id = roomId}) =>
        TypingStore.instance.apply(TypingUsers(roomId: id, users: users));

    tearDown(TypingStore.instance.clear);

    testWidgets('replaces the preview while someone types', (tester) async {
      await tester.runAsync(() => pumpTile(tester, room));
      expect(find.textContaining('hello'), findsOneWidget);

      typing([user('Alice')]);
      await tester.pump();
      expect(find.text('Alice is typing'), findsOneWidget);
      expect(find.byType(AnimatedEllipsis), findsOneWidget);
      expect(find.textContaining('hello'), findsNothing);

      typing([user('Alice'), user('Carol')]);
      await tester.pump();
      expect(find.text('Alice and Carol are typing'), findsOneWidget);

      typing([user('Alice'), user('Carol'), user('Dave')]);
      await tester.pump();
      expect(find.text('3 people are typing'), findsOneWidget);

      typing([user('Alice')], id: '!other:localhost');
      typing(const []);
      await tester.pump();
      expect(find.textContaining('typing'), findsNothing);
      expect(find.byType(AnimatedEllipsis), findsNothing);
      expect(find.textContaining('hello'), findsOneWidget);
    });

    testWidgets('counts two people whose names do not fit', (tester) async {
      await tester.runAsync(() => pumpTile(tester, room));
      typing([user('Alexandrina' * 4), user('Bartholomew' * 4)]);
      await tester.pump();
      expect(find.text('2 people are typing'), findsOneWidget);
    });

    testWidgets('a direct chat names nobody', (tester) async {
      typing([user('Alice')]);
      await tester.runAsync(
        () => pumpTile(tester, room.copyWith(isDirect: true)),
      );
      expect(find.text('typing'), findsOneWidget);
      expect(find.textContaining('Alice'), findsNothing);
    });

    testWidgets('the ellipsis stays still without animations', (tester) async {
      typing([user('Alice')]);
      await tester.runAsync(
        () => tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: appSupportedLocales,
            home: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Scaffold(
                body: RoomTile(
                  room: room,
                  actions: RoomTileActions(onPinToggle: () {}, onTap: () {}),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('…'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
    });
  });
}
