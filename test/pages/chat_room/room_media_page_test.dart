import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/room_media_page.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/thumbnail_page_route.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';

import '../../support/fake_native.dart';
import '../../support/silent_native.dart';
import '../../support/media_previews.dart';

final Uint8List _transparentPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

const _roomId = '!media:test';

RoomMediaHistoryItem _image(int index, DateTime timestamp) {
  return RoomMediaHistoryItem(
    eventId: '\$image$index',
    kind: RoomMediaKind.image,
    source: 'mxc://test/$index',
    fileName: 'image$index.png',
    timestamp: timestamp,
  );
}

/// Serves pages of [pageSize] images, one per day going back from
/// 2026-10-30, until [total] images were handed out.
class _FakeHistory {
  final int total;
  final int pageSize;
  final List<String?> requestedTokens = [];
  Object? failure;
  Completer<void>? gate;

  _FakeHistory({required this.total, this.pageSize = 30});

  Future<RoomMediaHistoryPage> call({
    required String roomId,
    String? from,
    required int limit,
  }) async {
    requestedTokens.add(from);
    await gate?.future;
    final failure = this.failure;
    if (failure != null) {
      throw failure;
    }
    final start = from == null ? 0 : int.parse(from);
    final end = (start + pageSize).clamp(0, total);
    return RoomMediaHistoryPage(
      items: [
        for (var i = start; i < end; i++)
          _image(i, DateTime(2026, 10, 30).subtract(Duration(days: i))),
      ],
      nextToken: end < total ? '$end' : null,
    );
  }
}

RoomMediaHistoryItem _video(int index, DateTime timestamp) {
  return RoomMediaHistoryItem(
    eventId: '\$video$index',
    kind: RoomMediaKind.video,
    source: 'mxc://test/video$index',
    fileName: 'video$index.mp4',
    timestamp: timestamp,
  );
}

/// Serves [pages] in order, the page at index `i` answering token `'i'` (or
/// no token for the first), and ends history after the last page.
class _ScriptedHistory {
  final List<List<RoomMediaHistoryItem>> pages;
  final List<String?> requestedTokens = [];
  Completer<void>? gate;

  _ScriptedHistory(this.pages);

  Future<RoomMediaHistoryPage> call({
    required String roomId,
    String? from,
    required int limit,
  }) async {
    requestedTokens.add(from);
    await gate?.future;
    final index = from == null ? 0 : int.parse(from);
    return RoomMediaHistoryPage(
      items: pages[index],
      nextToken: index + 1 < pages.length ? '${index + 1}' : null,
    );
  }
}

void main() {
  showMediaPreviews();
  useSilentNative();
  final repository = MessageImageRepository.instance;
  late final Future<Uint8List?> Function({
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

  setUpAll(() {
    originalFetcher = repository.fetcher;
    repository.fetcher = ({
      required roomId,
      required imageSource,
      required imageThumbnailSource,
      required width,
      required height,
      required original,
      required animated,
      required refetch,
    }) async => _transparentPng;
  });

  tearDownAll(() => repository.fetcher = originalFetcher);

  Future<void> pumpPage(
    WidgetTester tester,
    RoomMediaHistoryLoader loadHistory,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: RoomMediaGridPage(roomId: _roomId, loadHistory: loadHistory),
      ),
    );
  }

  testWidgets('shows a spinner, then the newest media grouped by month', (
    tester,
  ) async {
    final history = _FakeHistory(total: 40)..gate = Completer<void>();
    await pumpPage(tester, history.call);

    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    history.gate!.complete();
    await tester.pumpAndSettle();

    expect(history.requestedTokens.first, isNull);
    expect(find.text('October 2026'), findsOneWidget);
    expect(find.bySemanticsLabel('Image image0.png'), findsOneWidget);
  });

  testWidgets('scrolling to the end loads older pages until the start', (
    tester,
  ) async {
    final history = _FakeHistory(total: 200);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();
    final tokensBeforeScrolling = history.requestedTokens.length;

    for (var i = 0; i < 30; i++) {
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -2000));
      await tester.pumpAndSettle();
    }

    expect(history.requestedTokens.length, greaterThan(tokensBeforeScrolling));
    expect(history.requestedTokens, [
      null,
      '30',
      '60',
      '90',
      '120',
      '150',
      '180',
    ]);
    expect(find.text('April 2026'), findsOneWidget);
  });

  testWidgets('a short first page keeps loading to fill the viewport', (
    tester,
  ) async {
    final history = _FakeHistory(total: 12, pageSize: 4);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();

    expect(history.requestedTokens, [null, '4', '8']);
  });

  testWidgets('empty pages keep loading until older media turns up', (
    tester,
  ) async {
    final history = _ScriptedHistory([
      [],
      [],
      [],
      [_image(0, DateTime(2026, 3, 1))],
    ]);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();

    expect(history.requestedTokens, [null, '1', '2', '3']);
    expect(find.bySemanticsLabel('Image image0.png'), findsOneWidget);
  });

  testWidgets('empty pages up to the room start end in the empty state', (
    tester,
  ) async {
    final history = _ScriptedHistory([[], [], [], []]);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();

    expect(history.requestedTokens, [null, '1', '2', '3']);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('No images or videos in this room yet'), findsOneWidget);
  });

  testWidgets('shows the empty state for a room without media', (tester) async {
    await pumpPage(tester, _FakeHistory(total: 0).call);
    await tester.pumpAndSettle();

    expect(find.text('No images or videos in this room yet'), findsOneWidget);
  });

  testWidgets('a failed first page shows an inline error with retry', (
    tester,
  ) async {
    final history = _FakeHistory(total: 10)
      ..failure = const HubException('boom', code: HubErrorCode.network);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();

    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.textContaining('boom'), findsNothing);

    history.failure = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('Image image0.png'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets('a failed older page keeps the grid and retries inline', (
    tester,
  ) async {
    final history = _FakeHistory(total: 300);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();
    final pagesBeforeFailure = history.requestedTokens.length;

    history.failure = const HubException('boom', code: HubErrorCode.network);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -20000));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -20000));
    await tester.pumpAndSettle();

    expect(history.requestedTokens, hasLength(pagesBeforeFailure + 1));
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.textContaining('boom'), findsNothing);

    history.failure = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(history.requestedTokens.length, greaterThan(pagesBeforeFailure + 1));
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets('videos show a duration badge', (tester) async {
    Future<RoomMediaHistoryPage> loadVideo({
      required String roomId,
      String? from,
      required int limit,
    }) async => RoomMediaHistoryPage(
      items: [
        RoomMediaHistoryItem(
          eventId: r'$video',
          kind: RoomMediaKind.video,
          source: 'mxc://test/video',
          fileName: 'clip.mp4',
          duration: const Duration(minutes: 1, seconds: 23),
          timestamp: DateTime(2026, 10, 1),
        ),
      ],
    );
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: RoomMediaGridPage(roomId: _roomId, loadHistory: loadVideo),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('1:23'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
  });

  testWidgets('the video badge rides the picture to the player and back', (
    tester,
  ) async {
    // The file never arrives, so the player stays on the still frame.
    MeteorNative.instanceForTesting = FakeNative(failUnanswered: true)
      ..gates['message_media_file'] = Completer<void>();
    addTearDown(() => MeteorNative.instanceForTesting = null);
    Future<RoomMediaHistoryPage> loadVideo({
      required String roomId,
      String? from,
      required int limit,
    }) async => RoomMediaHistoryPage(
      items: [
        RoomMediaHistoryItem(
          eventId: r'$video',
          kind: RoomMediaKind.video,
          source: 'mxc://test/video',
          fileName: 'clip.mp4',
          duration: const Duration(minutes: 1, seconds: 23),
          width: 1280,
          height: 720,
          timestamp: DateTime(2026, 10, 1),
        ),
      ],
    );
    await pumpPage(tester, loadVideo);
    await tester.pumpAndSettle();

    final badges = find.byType(VideoBadge);
    final tile = tester.getRect(find.byType(GalleryThumbnail));
    final restingBadge = tester.getRect(badges);
    final player = find.byType(VideoPlayerPage);
    Finder flyingBadge() => badges.last;
    int? alpha() => thumbnailBadgeAlphaOf(tester.renderObject(flyingBadge()));
    RRect? badgeClip() =>
        thumbnailBadgeClipOf(tester.renderObject(flyingBadge()));
    RRect? pageClip() => thumbnailPageClipOf(tester.renderObject(player));

    /// The badge as it is drawn at [t] of the way between the tile and
    /// [target], where the player shows the video.
    Rect badgeAt(double t, Rect target) {
      final frame = Rect.lerp(tile, target, t)!.deflate(thumbnailBadgeInset);
      return Rect.fromLTRB(
        frame.right - restingBadge.width,
        frame.bottom - restingBadge.height,
        frame.right,
        frame.bottom,
      );
    }

    await tester.tapAt(tile.center);
    await tester.pump();
    expect(badges, findsNWidgets(2), reason: "the tile's and the way's");
    expect(tester.getRect(flyingBadge()), restingBadge);
    expect(alpha(), 255);
    expect(badgeClip()!.outerRect, rectMoreOrLessEquals(tile));
    expect(badgeClip()!.tlRadius, Radius.zero);

    await tester.pump(const Duration(milliseconds: 150));
    final openingT = Motion.enter.transform(0.5);
    final openingBadge = tester.getRect(flyingBadge());
    expect(alpha(), ((1 - openingT) * 255).round());
    expect(badgeClip(), pageClip());

    await tester.pump(const Duration(milliseconds: 151));
    expect(alpha(), isNull, reason: 'the page in place has no badge');
    final target = tester.getRect(find.byType(ThumbnailPageTarget));
    expect(openingBadge, rectMoreOrLessEquals(badgeAt(openingT, target)));
    expect(
      openingBadge.top,
      greaterThan(restingBadge.top + 50),
      reason: 'it moved with the picture',
    );

    await tester.tap(find.byType(BackButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 125));
    final closingT = 1 - Motion.exit.transform(0.5);
    expect(
      tester.getRect(flyingBadge()),
      rectMoreOrLessEquals(badgeAt(closingT, target)),
    );
    expect(alpha(), ((1 - closingT) * 255).round());
    expect(badgeClip(), pageClip());

    await tester.pump(const Duration(milliseconds: 125));
    expect(tester.getRect(flyingBadge()), rectMoreOrLessEquals(restingBadge));
    expect(alpha(), 255);

    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(player, findsNothing);
    expect(badges, findsOneWidget);
  });

  testWidgets('the image the gallery opened on stays when the settings '
      'tighten, and the others hide', (tester) async {
    final history = _FakeHistory(total: 3);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('Image image0.png'));
    await tester.pumpAndSettle();
    MediaPreviewPolicy.instance.config.value = const MediaPreviewConfig(
      mediaPreviews: MediaPreviewMode.off,
    );
    MediaPreviewPolicy.instance.takeRooms(const [
      RoomSummary(id: _roomId, name: 'Media', showsMediaPreviews: false),
    ]);
    await tester.pump();
    expect(find.text('Show image'), findsNothing);

    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(find.text('Show image'), findsOneWidget);
  });

  testWidgets('the gallery opened from the grid pages into older media', (
    tester,
  ) async {
    final history = _FakeHistory(total: 300);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();
    final loadedPages = history.requestedTokens.length;
    final loaded = loadedPages * history.pageSize;

    await tester.tap(find.bySemanticsLabel('Image image0.png'));
    await tester.pumpAndSettle();
    expect(find.text('$loaded / $loaded'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(find.text('${loaded - 1} / $loaded'), findsOneWidget);

    for (var i = 1; i < loaded - 1; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    expect(find.text('1 / $loaded'), findsOneWidget);
    expect(history.requestedTokens, hasLength(loadedPages));

    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();

    expect(history.requestedTokens, hasLength(loadedPages + 1));
    expect(history.requestedTokens.last, '$loaded');
    expect(
      find.text('${history.pageSize} / ${loaded + history.pageSize}'),
      findsOneWidget,
    );
  });

  testWidgets('closing the gallery stops its scan for older images', (
    tester,
  ) async {
    final videos = [
      for (var i = 1; i <= 150; i++)
        _video(i, DateTime(2026, 10, 30).subtract(Duration(days: i))),
    ];
    final history = _ScriptedHistory([
      [_image(0, DateTime(2026, 10, 30)), ...videos],
      for (var i = 0; i < 20; i++) [],
    ]);
    await pumpPage(tester, history.call);
    await tester.pumpAndSettle();
    expect(history.requestedTokens, [null]);

    await tester.tap(find.bySemanticsLabel('Image image0.png'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 1'), findsOneWidget);

    history.gate = Completer<void>();
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pump();
    expect(history.requestedTokens, [null, '1']);

    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pump(const Duration(seconds: 1));
    history.gate!.complete();
    await tester.pumpAndSettle();

    expect(history.requestedTokens, [null, '1']);
  });

  testWidgets('the gallery holds back swipes into older media after the '
      "grid's next page failed", (tester) async {
    var requests = 0;
    await pumpPage(tester, ({required roomId, from, required limit}) async {
      requests++;
      if (from == null) {
        return RoomMediaHistoryPage(
          items: [_image(0, DateTime(2026, 10, 30))],
          nextToken: '1',
        );
      }
      throw const HubException('offline', code: HubErrorCode.network);
    });
    await tester.pumpAndSettle();
    final requestsBeforeGallery = requests;

    await tester.tap(find.bySemanticsLabel('Image image0.png'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 5; i++) {
      await tester.timedDrag(
        find.byType(PageView),
        const Offset(300, 0),
        const Duration(milliseconds: 300),
      );
      await tester.pumpAndSettle();
    }
    expect(requests, requestsBeforeGallery + 1);

    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(requests, requestsBeforeGallery + 2);
  });
}
