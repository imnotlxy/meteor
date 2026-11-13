import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/thumbnail_page_route.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/video_thumbnail.dart';

import '../support/fake_native.dart';

const _pageSize = Size(800, 600);
const _thumbnailRadius = BorderRadius.all(Radius.circular(12));
const _thumbnailBox = Rect.fromLTWH(40, 300, 160, 120);

/// Where the player shows the still frame of a 16:9 video while it fetches
/// the file: as wide as the page, in the middle of what the app bar leaves.
final _restingStill = Rect.fromCenter(
  center: const Offset(400, 56 + (600 - 56) / 2),
  width: 800,
  height: 450,
);

const _video = PlayableVideo(
  roomId: '!room:localhost',
  source: 'mxc://localhost/clip',
  fileName: 'clip.webm',
  aspectRatio: 16 / 9,
);

void main() {
  late FakeNative native;
  late int listTaps;

  /// Reduced motion turned on while the app runs.
  final turnsReducedMotionOn = ValueNotifier(false);

  setUp(() {
    turnsReducedMotionOn.value = false;
    // The file never arrives, so the player stays on the still frame.
    native = FakeNative()..gates['message_media_file'] = Completer<void>();
    MeteorNative.instanceForTesting = native;
    listTaps = 0;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  final thumbnail = find.byKey(const ValueKey('thumbnail'));
  final still = find.byType(ThumbnailPageTarget);
  final player = find.byType(VideoPlayerPage);

  /// A list with the thumbnail of the message `v`, which opens [messageId]
  /// as the chat's video messages open theirs.
  Future<void> pumpList(
    WidgetTester tester, {
    String messageId = 'v',
    bool reducesMotion = false,
    ui.Image? picture,
  }) async {
    tester.view.physicalSize = _pageSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        builder: (context, child) => ValueListenableBuilder(
          valueListenable: turnsReducedMotionOn,
          builder: (context, turnedOn, _) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reducesMotion || turnedOn),
            child: child!,
          ),
        ),
        home: Scaffold(
          body: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => listTaps++,
            child: GalleryThumbnailScope(
              thumbnails: GalleryThumbnails(),
              child: Padding(
                padding: EdgeInsets.only(
                  left: _thumbnailBox.left,
                  top: _thumbnailBox.top,
                ),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: GalleryThumbnail(
                    key: const ValueKey('thumbnail'),
                    messageId: 'v',
                    fit: BoxFit.cover,
                    borderRadius: _thumbnailRadius,
                    child: Builder(
                      builder: (context) => GestureDetector(
                        onTap: () => VideoPlayerPage.open(
                          context,
                          video: _video,
                          messageId: messageId,
                        ),
                        child: SizedBox.fromSize(
                          size: _thumbnailBox.size,
                          child: picture == null
                              ? const ColoredBox(color: Color(0xFF336699))
                              : RawImage(image: picture, fit: BoxFit.cover),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Where the whole still frame is when it shows as the thumbnail, which
  /// crops its sides.
  final thumbnailStill = Rect.fromCenter(
    center: _thumbnailBox.center,
    width: 120 * 16 / 9,
    height: 120,
  );

  bool isThumbnailHidden(WidgetTester tester) =>
      isGalleryThumbnailHidden(tester.renderObject(thumbnail));

  /// What the route cuts the page to on its way, or null when it does not.
  RRect? pageClip(WidgetTester tester) =>
      thumbnailPageClipOf(tester.renderObject(player));

  /// Lets the way in or out run to its end. The player's progress
  /// indicator never settles.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  int? pageAlpha(WidgetTester tester) =>
      thumbnailPageAlphaOf(tester.renderObject(player));

  double stillOpacity(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find.ancestor(of: still, matching: find.byType(FadeTransition)).first,
      )
      .opacity
      .value;

  Matcher rectCloseTo(Rect expected) => within<Rect>(
    distance: 0.01,
    from: expected,
    distanceFunction: (a, b) => [
      (a.left - b.left).abs(),
      (a.top - b.top).abs(),
      (a.right - b.right).abs(),
      (a.bottom - b.bottom).abs(),
    ].reduce((a, b) => a > b ? a : b),
  );

  group('opening', () {
    testWidgets('grows the still frame out of the thumbnail', (tester) async {
      await pumpList(tester);

      await tester.tap(thumbnail);
      await tester.pump();

      expect(tester.getRect(still), rectCloseTo(thumbnailStill));
      expect(pageClip(tester), _thumbnailRadius.toRRect(_thumbnailBox));
      expect(pageAlpha(tester), isNull);
      expect(stillOpacity(tester), 1, reason: 'as bright as the thumbnail');
      expect(isThumbnailHidden(tester), isTrue);

      await tester.pump(const Duration(milliseconds: 150));
      final halfway = Motion.enter.transform(0.5);
      expect(
        tester.getRect(still),
        rectCloseTo(Rect.lerp(thumbnailStill, _restingStill, halfway)!),
      );
      expect(
        pageClip(tester)!.outerRect,
        rectCloseTo(
          Rect.lerp(_thumbnailBox, Offset.zero & _pageSize, halfway)!,
        ),
      );
      expect(stillOpacity(tester), moreOrLessEquals(0.75));
      expect(thumbnail, findsOneWidget, reason: 'the list stays in view');

      await tester.pump(const Duration(milliseconds: 150));
      expect(tester.getRect(still), rectCloseTo(_restingStill));
      expect(
        pageClip(tester),
        RRect.fromRectAndRadius(Offset.zero & _pageSize, Radius.zero),
      );
      expect(stillOpacity(tester), 0.5);

      await tester.pump(const Duration(milliseconds: 1));
      expect(tester.getRect(still), rectCloseTo(_restingStill));
      expect(pageClip(tester), isNull);
      expect(thumbnail, findsNothing, reason: 'the player covers the list');
    });

    testWidgets('takes no taps on its way', (tester) async {
      await pumpList(tester);
      await tester.tap(thumbnail);
      await settle(tester);
      final backButton = tester.getCenter(find.byType(BackButton));
      await tester.tap(find.byType(BackButton));
      await settle(tester);
      expect(player, findsNothing);

      await tester.tap(thumbnail);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // Where the back button will be, and where the list is below.
      await tester.tapAt(backButton, kind: PointerDeviceKind.mouse);
      await tester.tapAt(const Offset(700, 580));
      await settle(tester);

      expect(player, findsOneWidget);
      expect(listTaps, 0);
    });

    testWidgets('shows what the thumbnail showed until the still is read', (
      tester,
    ) async {
      final picture = (await tester.runAsync(() => createTestImage()))!;
      addTearDown(picture.dispose);
      await pumpList(tester, picture: picture);

      await tester.tap(thumbnail);
      await tester.pump();

      final standIn = find.descendant(
        of: still,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is RawImage && (widget.image?.isCloneOf(picture) ?? false),
        ),
      );
      expect(standIn, findsOneWidget);
      expect(tester.getRect(standIn), rectCloseTo(thumbnailStill));
      expect(
        find.descendant(of: still, matching: find.byType(VideoThumbnail)),
        findsNothing,
        reason: 'its placeholder would cover the picture while it loads',
      );
      await settle(tester);
    });

    testWidgets('keeps its way when the still gives way to a failure', (
      tester,
    ) async {
      native = FakeNative(failUnanswered: true)
        ..gates['message_media_file'] = Completer<void>();
      MeteorNative.instanceForTesting = native;
      await pumpList(tester);
      await tester.tap(thumbnail);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      native.gates['message_media_file']!.complete();
      await tester.pump();
      await tester.pump();
      expect(still, findsNothing);
      expect(find.text('Retry'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 50));
      final halfway = Motion.enter.transform(0.5);
      expect(pageAlpha(tester), isNull);
      expect(
        pageClip(tester)!.outerRect,
        rectCloseTo(
          Rect.lerp(_thumbnailBox, Offset.zero & _pageSize, halfway)!,
        ),
      );
      await settle(tester);
    });

    testWidgets('fades in when its thumbnail is not in view', (tester) async {
      await pumpList(tester, messageId: 'elsewhere');

      await tester.tap(thumbnail);
      await tester.pump();

      expect(pageAlpha(tester), 0);
      expect(pageClip(tester), isNull);
      expect(tester.getRect(still), rectCloseTo(_restingStill));

      await tester.pump(const Duration(milliseconds: 150));
      expect(pageAlpha(tester), (Motion.enter.transform(0.5) * 255).round());
      expect(tester.getRect(still), rectCloseTo(_restingStill));

      await settle(tester);
      expect(pageAlpha(tester), isNull);
    });

    testWidgets('is there at once under reduced motion', (tester) async {
      await pumpList(tester, reducesMotion: true);

      await tester.tap(thumbnail);
      await tester.pump();

      expect(tester.getRect(still), rectCloseTo(_restingStill));
      expect(pageClip(tester), isNull);
      expect(pageAlpha(tester), isNull);
    });
  });

  group('closing', () {
    testWidgets('shrinks the still frame back into the thumbnail', (
      tester,
    ) async {
      await pumpList(tester);
      await tester.tap(thumbnail);
      await settle(tester);

      await tester.tap(find.byType(BackButton));
      await tester.pump();
      expect(tester.getRect(still), rectCloseTo(_restingStill));

      await tester.pump(const Duration(milliseconds: 125));
      final halfway = 1 - Motion.exit.transform(0.5);
      expect(
        tester.getRect(still),
        rectCloseTo(Rect.lerp(thumbnailStill, _restingStill, halfway)!),
      );
      expect(
        pageClip(tester)!.outerRect,
        rectCloseTo(
          Rect.lerp(_thumbnailBox, Offset.zero & _pageSize, halfway)!,
        ),
      );
      expect(isThumbnailHidden(tester), isTrue);

      await tester.pump(const Duration(milliseconds: 125));
      expect(tester.getRect(still), rectCloseTo(thumbnailStill));
      expect(pageClip(tester), _thumbnailRadius.toRRect(_thumbnailBox));

      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(player, findsNothing);
      expect(isThumbnailHidden(tester), isFalse);
    });

    testWidgets('is gone at once under reduced motion', (tester) async {
      await pumpList(tester, reducesMotion: true);
      await tester.tap(thumbnail);
      await tester.pump();

      await tester.tap(find.byType(BackButton));
      await tester.pump();
      await tester.pump();

      expect(player, findsNothing);
      expect(isThumbnailHidden(tester), isFalse);
    });
  });

  group('reduced motion turned on', () {
    /// Lets the route see the setting: it settles after the frame that
    /// rebuilds with it, and is drawn so in the next.
    Future<void> turnOn(WidgetTester tester) async {
      turnsReducedMotionOn.value = true;
      await tester.pump();
      await tester.pump();
    }

    testWidgets('on the way in puts the page in place at once', (tester) async {
      await pumpList(tester);
      await tester.tap(thumbnail);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(pageClip(tester), isNotNull);

      await turnOn(tester);

      expect(tester.getRect(still), rectCloseTo(_restingStill));
      expect(pageClip(tester), isNull);
      expect(thumbnail, findsNothing, reason: 'the player covers the list');
    });

    testWidgets('on the way out takes the page away at once', (tester) async {
      await pumpList(tester);
      await tester.tap(thumbnail);
      await settle(tester);
      await tester.tap(find.byType(BackButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(pageClip(tester), isNotNull);

      await turnOn(tester);

      expect(player, findsNothing);
      expect(isThumbnailHidden(tester), isFalse);
    });

    testWidgets('while the page is open makes its way out instant', (
      tester,
    ) async {
      await pumpList(tester);
      await tester.tap(thumbnail);
      await settle(tester);

      await turnOn(tester);
      await tester.tap(find.byType(BackButton));
      await tester.pump();
      await tester.pump();

      expect(player, findsNothing);
      expect(isThumbnailHidden(tester), isFalse);
    });
  });

  testWidgets('a page taken away without its way out shows the thumbnail', (
    tester,
  ) async {
    await pumpList(tester);
    await tester.tap(thumbnail);
    await settle(tester);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final route = ModalRoute.of(tester.element(player))!;
    navigator.removeRoute(route);
    await tester.pump();

    expect(player, findsNothing);
    expect(isThumbnailHidden(tester), isFalse);
    expect(native.commands, isNotEmpty);
  });
}
