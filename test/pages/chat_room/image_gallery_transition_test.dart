import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_route.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../../support/media_previews.dart';
import '../../support/silent_native.dart';

final Uint8List _transparentPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0B, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x60, 0x00, 0x02, 0x00,
  0x00, 0x05, 0x00, 0x01, 0x7A, 0x5E, 0xAB, 0x3F, 0x00, 0x00, 0x00, 0x00,
  0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

const _roomId = '!gallery-transition:test';
const _pageSize = Size(360, 640);

/// Wide enough for the gallery to show its buttons to the next images.
const _widePageSize = Size(800, 600);
const _imageSize = Size(400, 300);
const _tallImageSize = Size(300, 600);

/// Where a 400×300 image rests in the gallery of a [_pageSize] page.
const _restingImage = Rect.fromLTWH(0, 185, 360, 270);

/// The image before the gallery's first, which only a loaded page has.
const _olderId = 'older';

const _headerHeight = 100.0;
const _thumbnailRadius = BorderRadius.all(Radius.circular(12));

/// A list of thumbnails under a header, each opening the gallery at its
/// image the way the chat room does.
class _ThumbnailList extends StatelessWidget {
  final GalleryThumbnails thumbnails;
  final int imageCount;

  /// The messages whose images have a thumbnail in the list.
  final List<String> thumbnailIds;
  final Size thumbnailSize;
  final BoxFit fit;

  /// The size of each image, or null when none is known.
  final Size? imageSize;
  final GalleryPageLoader? loadPage;
  final VoidCallback? onThumbnailBuilt;

  /// What the thumbnails paint, instead of a placeholder.
  final ui.Image? picture;

  const _ThumbnailList({
    required this.thumbnails,
    required this.imageCount,
    required this.thumbnailIds,
    required this.thumbnailSize,
    required this.fit,
    required this.imageSize,
    required this.loadPage,
    required this.onThumbnailBuilt,
    this.picture,
  });

  void _open(BuildContext context, String messageId) {
    Navigator.of(context).push(
      GalleryRoute<void>(
        motion: Motion.of(context),
        thumbnails: thumbnails,
        builder: (context) => ImageGalleryPage(
          roomId: _roomId,
          loadPage: loadPage,
          images: [
            for (var i = 0; i < imageCount; i++)
              GalleryImageItem(
                messageId: '$i',
                imageSource: 'mxc://test/$i',
                imageThumbnailSource: null,
                imageBlurhash: null,
                imageWidth: imageSize?.width.toInt(),
                imageHeight: imageSize?.height.toInt(),
                timestamp: DateTime(2026),
              ),
          ],
          initialIndex: int.parse(messageId),
          onSaveEditedImage: (_) async {},
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          const SizedBox(height: _headerHeight),
          Expanded(
            child: GalleryThumbnailScope(
              thumbnails: thumbnails,
              child: ListView(
                padding: EdgeInsets.zero,
                children: [
                  for (final id in thumbnailIds)
                    Align(
                      alignment: Alignment.topLeft,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 10, 0, 10),
                        child: GalleryThumbnail(
                          key: ValueKey('thumbnail$id'),
                          messageId: id,
                          fit: fit,
                          borderRadius: _thumbnailRadius,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _open(context, id),
                            child: Builder(
                              builder: (context) {
                                onThumbnailBuilt?.call();
                                return SizedBox.fromSize(
                                  size: thumbnailSize,
                                  child: picture == null
                                      ? const Placeholder()
                                      : RawImage(image: picture),
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

void main() {
  showMediaPreviews();
  useSilentNative();

  /// Reduced motion turned on while the app runs.
  final turnsReducedMotionOn = ValueNotifier(false);
  setUp(() => turnsReducedMotionOn.value = false);

  final gallery = find.byType(ImageGalleryPage);
  Finder thumbnail(int index) => find.byKey(ValueKey('thumbnail$index'));

  Future<void> pumpList(
    WidgetTester tester, {
    int imageCount = 3,
    int? thumbnailCount,
    bool hasOlderThumbnail = false,
    Size thumbnailSize = const Size(200, 150),
    BoxFit fit = BoxFit.contain,
    Size? imageSize = _imageSize,
    Size pageSize = _pageSize,
    bool reducesMotion = false,
    bool hasImagesAtHand = true,
    bool isOverAnotherPage = false,
    GalleryPageLoader? loadPage,
    VoidCallback? onThumbnailBuilt,
    ui.Image? picture,
  }) async {
    tester.view.physicalSize = pageSize * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    MediaByteCache.instance.clear();
    if (hasImagesAtHand) {
      final repository = MessageImageRepository.instance;
      for (final id in [for (var i = 0; i < imageCount; i++) '$i', _olderId]) {
        MediaByteCache.instance.seedForTesting(
          repository.buildKey(_roomId, 'mxc://test/$id'),
          _transparentPng,
        );
      }
    }
    final list = _ThumbnailList(
      thumbnails: GalleryThumbnails(),
      imageCount: imageCount,
      thumbnailIds: [
        for (var i = 0; i < (thumbnailCount ?? imageCount); i++) '$i',
        if (hasOlderThumbnail) _olderId,
      ],
      thumbnailSize: thumbnailSize,
      fit: fit,
      imageSize: imageSize,
      loadPage: loadPage,
      onThumbnailBuilt: onThumbnailBuilt,
      picture: picture,
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) => ValueListenableBuilder(
          valueListenable: turnsReducedMotionOn,
          builder: (context, turnedOn, _) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reducesMotion || turnedOn),
            child: child!,
          ),
        ),
        // An initial route is put over the routes its path leads through.
        initialRoute: isOverAnotherPage ? '/list' : '/',
        routes: {
          '/': (context) => isOverAnotherPage ? const Scaffold() : list,
          '/list': (context) => list,
        },
      ),
    );
  }

  /// A page with the image before the gallery's first, which is a tall one.
  RoomMediaPage olderPage() => RoomMediaPage(
    items: [
      RoomMediaItem(
        messageId: _olderId,
        imageSource: 'mxc://test/$_olderId',
        imageWidth: _tallImageSize.width.toInt(),
        imageHeight: _tallImageSize.height.toInt(),
        timestamp: DateTime(2025),
      ),
    ],
    reachedBoundary: true,
  );

  /// Where the whole of an image of [imageSize] is in [box], which shows
  /// all of it.
  Rect imageIn(Rect box, Size imageSize) => Alignment.center.inscribe(
    applyBoxFit(BoxFit.contain, imageSize, box.size).destination,
    box,
  );

  /// Opens the gallery and stops on the first frame of its way in.
  Future<void> startOpening(WidgetTester tester, int index) async {
    await tester.tap(thumbnail(index));
    await tester.pump();
  }

  Future<void> open(WidgetTester tester, int index) async {
    await startOpening(tester, index);
    await tester.pumpAndSettle();
    expect(gallery, findsOneWidget);
  }

  /// The gallery's page of the image of [messageId].
  Finder pageOf(String messageId) =>
      find.descendant(of: gallery, matching: find.byKey(ValueKey(messageId)));

  /// Where the gallery draws its image, zoomed and all: the only one it
  /// shows, or the one in [page].
  Rect shownImage(
    WidgetTester tester, {
    Size imageSize = _imageSize,
    Finder? page,
  }) => imageIn(
    tester.getRect(
      find
          .descendant(
            of: find.descendant(
              of: page ?? gallery,
              matching: find.byType(InteractiveViewer),
            ),
            matching: find.byType(Image),
          )
          .first,
    ),
    imageSize,
  );

  /// The part of [shownImage] that is not cut off by anything around it.
  Rect shownPart(WidgetTester tester, {Size imageSize = _imageSize}) {
    final image = tester.renderObject(
      find.descendant(of: gallery, matching: find.byType(Image)).first,
    );
    var part = shownImage(tester, imageSize: imageSize);
    RenderObject child = image;
    for (
      var ancestor = image.parent;
      ancestor != null;
      child = ancestor, ancestor = ancestor.parent
    ) {
      final cut = switch (ancestor) {
        RenderClipRRect(:final clipper?, :final size) =>
          clipper.getClip(size).outerRect,
        _ => ancestor.describeApproximatePaintClip(child),
      };
      if (cut != null) {
        part = part.intersect(
          MatrixUtils.transformRect(ancestor.getTransformTo(null), cut),
        );
      }
    }
    return part;
  }

  /// What the gallery cuts its image to on its way, or null at rest.
  RRect? flightClip(WidgetTester tester) {
    final clip = tester.widget<ClipRRect>(
      find.descendant(of: gallery, matching: find.byType(ClipRRect)),
    );
    return clip.clipper?.getClip(_pageSize);
  }

  double imageOpacity(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find
            .descendant(of: gallery, matching: find.byType(FadeTransition))
            .first,
      )
      .opacity
      .value;

  double scrimOpacity(WidgetTester tester) => tester
      .widget<ColoredBox>(
        find.descendant(of: gallery, matching: find.byType(ColoredBox)).first,
      )
      .color
      .a;

  bool isHidden(WidgetTester tester, int index) => isGalleryThumbnailHidden(
    tester.renderObject(
      find.byKey(ValueKey('thumbnail$index'), skipOffstage: false),
    ),
  );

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

  Future<TestGesture> dragImage(
    WidgetTester tester,
    Offset offset, {
    int steps = 10,
  }) async {
    final gesture = await tester.startGesture(_pageSize.center(Offset.zero));
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < steps; i++) {
      await gesture.moveBy(offset / steps.toDouble());
      await tester.pump(const Duration(milliseconds: 16));
    }
    return gesture;
  }

  group('opening', () {
    testWidgets('grows the image out of its thumbnail', (tester) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(1));

      await startOpening(tester, 1);

      expect(shownImage(tester), rectCloseTo(thumbnailRect));
      expect(flightClip(tester), _thumbnailRadius.toRRect(thumbnailRect));
      expect(scrimOpacity(tester), 0);
      expect(imageOpacity(tester), 1);
      expect(isHidden(tester, 1), isTrue);
      expect(isHidden(tester, 0), isFalse);
      expect(thumbnail(1), paintsNothing);
      expect(thumbnail(0), isNot(paintsNothing));

      await tester.pump(const Duration(milliseconds: 150));
      final halfway = Motion.enter.transform(0.5);
      expect(
        shownImage(tester),
        rectCloseTo(Rect.lerp(thumbnailRect, _restingImage, halfway)!),
      );
      expect(scrimOpacity(tester), moreOrLessEquals(halfway));
      expect(thumbnail(1), findsOneWidget, reason: 'the list stays in view');

      await tester.pump(const Duration(milliseconds: 149));
      expect(scrimOpacity(tester), lessThan(1));

      await tester.pump(const Duration(milliseconds: 1));
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(flightClip(tester)!.outerRect, _restingImage);
      expect(scrimOpacity(tester), 1);

      await tester.pump(const Duration(milliseconds: 1));
      expect(flightClip(tester), isNull);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('grows a cropping thumbnail from what it shows', (
      tester,
    ) async {
      await pumpList(
        tester,
        thumbnailSize: const Size(120, 120),
        fit: BoxFit.cover,
      );
      final thumbnailRect = tester.getRect(thumbnail(0));

      await startOpening(tester, 0);

      expect(
        shownImage(tester),
        rectCloseTo(
          Rect.fromCenter(
            center: thumbnailRect.center,
            width: 160,
            height: 120,
          ),
        ),
      );
      expect(flightClip(tester), _thumbnailRadius.toRRect(thumbnailRect));
    });

    testWidgets('grows from the part of a thumbnail its list shows', (
      tester,
    ) async {
      await pumpList(tester, imageCount: 6);
      await tester.drag(find.byType(ListView), const Offset(0, -60));
      await tester.pump();
      final thumbnailRect = tester.getRect(thumbnail(0));
      expect(thumbnailRect.top, lessThan(_headerHeight));

      await tester.tapAt(thumbnailRect.bottomCenter - const Offset(0, 10));
      await tester.pump();

      expect(shownImage(tester), rectCloseTo(thumbnailRect));
      expect(
        flightClip(tester)!.outerRect,
        Rect.fromLTRB(
          thumbnailRect.left,
          _headerHeight,
          thumbnailRect.right,
          thumbnailRect.bottom,
        ),
      );
    });

    testWidgets('fades in an image whose size is not known', (tester) async {
      await pumpList(tester, imageSize: null);

      await startOpening(tester, 0);

      expect(flightClip(tester), isNull);
      expect(imageOpacity(tester), 0);
      expect(shownImage(tester), rectCloseTo(_restingImage));

      await tester.pump(const Duration(milliseconds: 150));
      expect(
        imageOpacity(tester),
        moreOrLessEquals(Motion.enter.transform(0.5)),
      );
      expect(shownImage(tester), rectCloseTo(_restingImage));

      await tester.pump(const Duration(milliseconds: 150));
      expect(imageOpacity(tester), 1);
    });

    testWidgets('is there at once under reduced motion', (tester) async {
      await pumpList(tester, reducesMotion: true);

      await startOpening(tester, 1);

      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(flightClip(tester), isNull);
      expect(scrimOpacity(tester), 1);
      expect(imageOpacity(tester), 1);
      expect(tester.hasRunningAnimations, isFalse);
    });
  });

  group('closing', () {
    testWidgets('shrinks the image back into its thumbnail', (tester) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(1));
      await open(tester, 1);
      expect(thumbnail(1), findsNothing, reason: 'the gallery covers the list');

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pump();
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(flightClip(tester)!.outerRect, _restingImage);

      await tester.pump(const Duration(milliseconds: 125));
      final halfway = 1 - Motion.exit.transform(0.5);
      expect(
        shownImage(tester),
        rectCloseTo(Rect.lerp(thumbnailRect, _restingImage, halfway)!),
      );
      expect(scrimOpacity(tester), moreOrLessEquals(halfway));
      expect(isHidden(tester, 1), isTrue);

      await tester.pump(const Duration(milliseconds: 125));
      expect(shownImage(tester), rectCloseTo(thumbnailRect));
      expect(flightClip(tester), _thumbnailRadius.toRRect(thumbnailRect));
      expect(scrimOpacity(tester), 0);
      expect(isHidden(tester, 1), isTrue);

      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(gallery, findsNothing);
      expect(isHidden(tester, 1), isFalse);
    });

    testWidgets('shrinks into the thumbnail of the image paged to', (
      tester,
    ) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(2));
      await open(tester, 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget);
      expect(isHidden(tester, 1), isFalse);
      expect(isHidden(tester, 2), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(shownImage(tester), rectCloseTo(thumbnailRect));

      await tester.pumpAndSettle();
      expect(isHidden(tester, 2), isFalse);
    });

    testWidgets('fades out an image whose thumbnail the list does not show', (
      tester,
    ) async {
      await pumpList(tester, imageCount: 8);
      await open(tester, 0);

      for (var i = 0; i < 7; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
      }
      expect(find.text('8 / 8'), findsOneWidget);
      expect(isHidden(tester, 0), isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 125));

      expect(flightClip(tester), isNull);
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(
        imageOpacity(tester),
        moreOrLessEquals(1 - Motion.exit.transform(0.5)),
      );

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
    });

    testWidgets('fades out an image that has no thumbnail', (tester) async {
      await pumpList(tester, thumbnailCount: 1);
      await open(tester, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 125));

      expect(flightClip(tester), isNull);
      expect(imageOpacity(tester), lessThan(1));
    });

    testWidgets('is gone at once under reduced motion', (tester) async {
      await pumpList(tester, reducesMotion: true);
      await startOpening(tester, 1);

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pump();
      await tester.pump();

      expect(gallery, findsNothing);
      expect(isHidden(tester, 1), isFalse);
      expect(tester.hasRunningAnimations, isFalse);
    });
  });

  group('closing while the image moves', () {
    testWidgets('leaves from where a zoom has brought a tall image', (
      tester,
    ) async {
      await pumpList(tester, imageSize: _tallImageSize);
      final thumbnailImage = imageIn(
        tester.getRect(thumbnail(1)),
        _tallImageSize,
      );
      await open(tester, 1);
      await tester.tapAt(_pageSize.center(Offset.zero));
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(_pageSize.center(Offset.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final zoomed = shownImage(tester, imageSize: _tallImageSize);
      expect(
        zoomed.width,
        inExclusiveRange(_pageSize.height / 2, _pageSize.height / 2 * 2.5),
        reason: 'the zoom is under way',
      );

      final inPage = zoomed.intersect(Offset.zero & _pageSize);
      expect(inPage, isNot(zoomed), reason: 'the page cuts the image');
      expect(shownPart(tester, imageSize: _tallImageSize), rectCloseTo(inPage));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(
        shownImage(tester, imageSize: _tallImageSize),
        rectCloseTo(zoomed),
      );
      expect(shownPart(tester, imageSize: _tallImageSize), rectCloseTo(inPage));

      await tester.pump(const Duration(milliseconds: 125));
      final halfway = 1 - Motion.exit.transform(0.5);
      expect(
        shownImage(tester, imageSize: _tallImageSize),
        rectCloseTo(Rect.lerp(thumbnailImage, zoomed, halfway)!),
      );
      expect(
        shownPart(tester, imageSize: _tallImageSize),
        rectCloseTo(Rect.lerp(thumbnailImage, inPage, halfway)!),
      );

      await tester.pump(const Duration(milliseconds: 125));
      expect(
        shownImage(tester, imageSize: _tallImageSize),
        rectCloseTo(thumbnailImage),
      );
      expect(
        shownPart(tester, imageSize: _tallImageSize),
        rectCloseTo(thumbnailImage),
      );
      expect(flightClip(tester), _thumbnailRadius.toRRect(thumbnailImage));

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
    });

    testWidgets('leaves from where the image is on its way back from a drag', (
      tester,
    ) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(1));
      await open(tester, 1);
      final gesture = await dragImage(tester, const Offset(0, 80));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final onWayBack = shownImage(tester);
      final scrimOnWayBack = scrimOpacity(tester);
      expect(onWayBack.center.dy, greaterThan(_restingImage.center.dy));
      expect(scrimOnWayBack, lessThan(1));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(shownImage(tester), rectCloseTo(onWayBack));
      expect(scrimOpacity(tester), scrimOnWayBack);

      await tester.pump(const Duration(milliseconds: 125));
      final halfway = 1 - Motion.exit.transform(0.5);
      expect(
        shownImage(tester),
        rectCloseTo(Rect.lerp(thumbnailRect, onWayBack, halfway)!),
      );
      expect(scrimOpacity(tester), moreOrLessEquals(scrimOnWayBack * halfway));

      await tester.pump(const Duration(milliseconds: 125));
      expect(shownImage(tester), rectCloseTo(thumbnailRect));
      expect(flightClip(tester), _thumbnailRadius.toRRect(thumbnailRect));

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
      expect(isHidden(tester, 1), isFalse);
    });

    testWidgets('leaves from where a finger holds the image', (tester) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(1));
      await open(tester, 1);
      final gesture = await dragImage(tester, const Offset(0, 40));
      final held = shownImage(tester);
      expect(held.center.dy, greaterThan(_restingImage.center.dy));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(shownImage(tester), rectCloseTo(held));

      await gesture.moveBy(const Offset(0, 40));
      await tester.pump(const Duration(milliseconds: 125));
      expect(
        shownImage(tester),
        rectCloseTo(
          Rect.lerp(thumbnailRect, held, 1 - Motion.exit.transform(0.5))!,
        ),
      );

      await gesture.up();
      await tester.pump(const Duration(milliseconds: 125));
      expect(shownImage(tester), rectCloseTo(thumbnailRect));

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
    });

    testWidgets('leaves the page below open when a finger holds the image far '
        'down under reduced motion', (tester) async {
      await pumpList(tester, isOverAnotherPage: true, reducesMotion: true);
      await startOpening(tester, 1);
      final gesture = await dragImage(tester, const Offset(0, 200));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(gallery, findsNothing);
      expect(thumbnail(1), findsOneWidget);
    });

    testWidgets('leaves from where a flung zoomed image is', (tester) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(1));
      await open(tester, 1);
      await tester.tapAt(_pageSize.center(Offset.zero));
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(_pageSize.center(Offset.zero));
      await tester.pumpAndSettle();
      final zoomedInPlace = shownImage(tester);
      await tester.flingFrom(
        _pageSize.center(Offset.zero),
        const Offset(-40, 0),
        800,
      );
      await tester.pump(const Duration(milliseconds: 16));
      final gliding = shownImage(tester);
      expect(gliding.width, _restingImage.width * 2.5);
      expect(gliding.left, lessThan(zoomedInPlace.left));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 125));
      expect(
        shownImage(tester),
        rectCloseTo(
          Rect.lerp(thumbnailRect, gliding, 1 - Motion.exit.transform(0.5))!,
        ),
      );

      await tester.pump(const Duration(milliseconds: 125));
      expect(shownImage(tester), rectCloseTo(thumbnailRect));
    });

    testWidgets('a page on its way to its place stops there', (tester) async {
      await pumpList(tester);
      final thumbnailRects = [
        for (var i = 0; i < 3; i++) tester.getRect(thumbnail(i)),
      ];
      await open(tester, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final shown = find.text('3 / 3').evaluate().isEmpty ? 1 : 2;
      final thumbnailRect = thumbnailRects[shown];
      final onItsWay = shownImage(tester, page: pageOf('$shown'));
      expect(onItsWay.left, isNot(moreOrLessEquals(0)));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 125));
      expect(
        shownImage(tester, page: pageOf('$shown')),
        rectCloseTo(
          Rect.lerp(thumbnailRect, onItsWay, 1 - Motion.exit.transform(0.5))!,
        ),
      );

      await tester.pump(const Duration(milliseconds: 125));
      expect(
        shownImage(tester, page: pageOf('$shown')),
        rectCloseTo(thumbnailRect),
      );

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
    });
  });

  group('older images loaded', () {
    testWidgets('on the way in come out of their own thumbnail', (
      tester,
    ) async {
      final page = Completer<RoomMediaPage>();
      await pumpList(
        tester,
        imageCount: 1,
        hasOlderThumbnail: true,
        pageSize: _widePageSize,
        loadPage: ({required anchorMessageId, required direction}) =>
            page.future,
      );
      final olderThumbnail = tester.getRect(
        find.byKey(const ValueKey('thumbnail$_olderId')),
      );
      final olderThumbnailImage = imageIn(olderThumbnail, _tallImageSize);
      await startOpening(tester, 0);
      await tester.pump(const Duration(milliseconds: 50));
      expect(flightClip(tester), isNotNull);

      await tester.tap(find.byIcon(Icons.chevron_left));
      page.complete(olderPage());
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('1 / 2'), findsOneWidget);
      expect(pageOf('0'), findsNothing);
      final onItsWay = Motion.enter.transform(1 / 3);
      expect(
        shownImage(tester, imageSize: _tallImageSize),
        rectCloseTo(
          Rect.lerp(
            olderThumbnailImage,
            imageIn(Offset.zero & _widePageSize, _tallImageSize),
            onItsWay,
          )!,
        ),
      );
      expect(
        flightClip(tester),
        BorderRadius.lerp(
          _thumbnailRadius,
          BorderRadius.zero,
          onItsWay,
        )!.toRRect(
          Rect.lerp(
            olderThumbnailImage,
            imageIn(Offset.zero & _widePageSize, _tallImageSize),
            onItsWay,
          )!,
        ),
      );
      expect(isHidden(tester, 0), isFalse);

      await tester.pumpAndSettle();
      expect(flightClip(tester), isNull);
    });

    testWidgets('on the way in fade in without a thumbnail', (tester) async {
      final page = Completer<RoomMediaPage>();
      await pumpList(
        tester,
        imageCount: 1,
        pageSize: _widePageSize,
        loadPage: ({required anchorMessageId, required direction}) =>
            page.future,
      );
      await startOpening(tester, 0);
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byIcon(Icons.chevron_left));
      page.complete(olderPage());
      await tester.pump(const Duration(milliseconds: 50));

      expect(flightClip(tester), isNull);
      expect(
        imageOpacity(tester),
        moreOrLessEquals(Motion.enter.transform(1 / 3)),
      );
      expect(
        shownImage(tester, imageSize: _tallImageSize),
        rectCloseTo(imageIn(Offset.zero & _widePageSize, _tallImageSize)),
      );
    });

    testWidgets('on the way out are left out', (tester) async {
      final page = Completer<RoomMediaPage>();
      await pumpList(
        tester,
        imageCount: 1,
        hasOlderThumbnail: true,
        pageSize: _widePageSize,
        loadPage: ({required anchorMessageId, required direction}) =>
            page.future,
      );
      final thumbnailRect = tester.getRect(thumbnail(0));
      await open(tester, 0);
      final resting = shownImage(tester);
      await tester.tap(find.byIcon(Icons.chevron_left));
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      page.complete(olderPage());
      await tester.pump(const Duration(milliseconds: 25));

      expect(find.text('1 / 1'), findsOneWidget);
      expect(
        shownImage(tester),
        rectCloseTo(
          Rect.lerp(thumbnailRect, resting, 1 - Motion.exit.transform(0.5))!,
        ),
      );
      expect(isHidden(tester, 0), isTrue);

      await tester.pump(const Duration(milliseconds: 125));
      expect(shownImage(tester), rectCloseTo(thumbnailRect));
      expect(flightClip(tester), _thumbnailRadius.toRRect(thumbnailRect));

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
      expect(isHidden(tester, 0), isFalse);
    });
  });

  group('dragging the image down', () {
    testWidgets('moves it with the finger over the list', (tester) async {
      await pumpList(tester);
      await open(tester, 1);

      final gesture = await dragImage(tester, const Offset(0, 80));

      final dragged = shownImage(tester);
      expect(dragged.center.dy, greaterThan(_restingImage.center.dy + 40));
      expect(dragged.width, lessThan(_restingImage.width));
      expect(scrimOpacity(tester), inExclusiveRange(0.7, 1));
      expect(thumbnail(0), findsOneWidget, reason: 'the list shows through');
      expect(isHidden(tester, 1), isTrue);

      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('springs back when let go early', (tester) async {
      await pumpList(tester);
      await open(tester, 1);

      final gesture = await dragImage(tester, const Offset(0, 80));
      final dragged = shownImage(tester);
      await gesture.up();
      await tester.pump();

      await tester.pump(const Duration(milliseconds: 100));
      expect(
        shownImage(tester).center.dy,
        inExclusiveRange(_restingImage.center.dy, dragged.center.dy),
      );

      await tester.pump(const Duration(milliseconds: 100));
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(scrimOpacity(tester), 1);

      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(gallery, findsOneWidget);
      expect(thumbnail(0), findsNothing, reason: 'the gallery covers the list');
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('is back at once when let go early under reduced motion', (
      tester,
    ) async {
      await pumpList(tester, reducesMotion: true);
      await startOpening(tester, 1);

      final gesture = await dragImage(tester, const Offset(0, 80));
      expect(shownImage(tester), isNot(rectCloseTo(_restingImage)));
      await gesture.up();
      await tester.pump();

      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(scrimOpacity(tester), 1);
      expect(gallery, findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('closes the gallery from where the image was let go', (
      tester,
    ) async {
      await pumpList(tester);
      final thumbnailRect = tester.getRect(thumbnail(1));
      await open(tester, 1);

      final gesture = await dragImage(tester, const Offset(30, 160));
      final dragged = shownImage(tester);
      final draggedScrim = scrimOpacity(tester);
      await gesture.up();
      await tester.pump();

      expect(shownImage(tester), rectCloseTo(dragged));

      await tester.pump(const Duration(milliseconds: 125));
      final halfway = 1 - Motion.exit.transform(0.5);
      expect(
        shownImage(tester),
        rectCloseTo(Rect.lerp(thumbnailRect, dragged, halfway)!),
      );
      expect(scrimOpacity(tester), moreOrLessEquals(draggedScrim * halfway));

      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
      expect(isHidden(tester, 1), isFalse);
    });

    testWidgets('closes the gallery when flung, however short', (tester) async {
      await pumpList(tester);
      await open(tester, 1);

      await tester.flingFrom(
        _pageSize.center(Offset.zero),
        const Offset(0, 50),
        1500,
      );
      await tester.pumpAndSettle();

      expect(gallery, findsNothing);
    });

    testWidgets('springs back when a second finger joins', (tester) async {
      await pumpList(tester);
      await open(tester, 1);

      final first = await dragImage(tester, const Offset(0, 160));
      final second = await tester.startGesture(
        _pageSize.center(Offset.zero) + const Offset(60, 0),
        pointer: 2,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await second.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await first.up();
      await second.up();
      await tester.pumpAndSettle();

      expect(gallery, findsOneWidget);
      expect(
        tester.getRect(
          find.descendant(
            of: gallery,
            matching: find.byType(InteractiveViewer),
          ),
        ),
        Offset.zero & _pageSize,
      );
      expect(scrimOpacity(tester), 1);
    });

    testWidgets('does not move an image dragged up or sideways', (
      tester,
    ) async {
      await pumpList(tester);
      await open(tester, 1);

      final up = await dragImage(tester, const Offset(0, -160));
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(scrimOpacity(tester), 1);
      await up.up();
      await tester.pumpAndSettle();
      expect(gallery, findsOneWidget);

      final sideways = await dragImage(tester, const Offset(-300, 60));
      expect(scrimOpacity(tester), 1);
      await sideways.up();
      await tester.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget);
    });

    testWidgets('fades the list in and shrinks the image as it goes', (
      tester,
    ) async {
      await pumpList(tester);
      await open(tester, 1);

      final gesture = await dragImage(tester, const Offset(0, 80));

      // A drag over half the page's height leaves nothing of the scrim and
      // the image 30% smaller, shrunk towards where the finger moved it.
      final fadeDistance = _pageSize.height / 2;
      final dragged = 1 - scrimOpacity(tester);
      expect(dragged, inExclusiveRange(0.1, 0.25));
      final image = shownImage(tester);
      expect(
        image.width,
        moreOrLessEquals(_restingImage.width * (1 - 0.3 * dragged)),
      );
      expect(
        image.center,
        offsetMoreOrLessEquals(
          _restingImage.center + Offset(0, dragged * fadeDistance),
        ),
      );
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('closes the gallery by mouse too', (tester) async {
      await pumpList(tester);
      await open(tester, 1);

      final gesture = await tester.startGesture(
        _pageSize.center(Offset.zero),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 16));
      for (var i = 0; i < 10; i++) {
        await gesture.moveBy(const Offset(0, 16));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(scrimOpacity(tester), lessThan(1));
      expect(thumbnail(0), findsOneWidget, reason: 'the list shows through');

      await gesture.up();
      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
    });

    testWidgets('springs back by mouse with no ticker left behind', (
      tester,
    ) async {
      await pumpList(tester);
      await open(tester, 1);

      final gesture = await tester.startGesture(
        _pageSize.center(Offset.zero),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(const Offset(0, 60));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(scrimOpacity(tester), inExclusiveRange(0, 1));

      await tester.pump(const Duration(milliseconds: 101));
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(scrimOpacity(tester), 1);
      expect(tester.binding.transientCallbackCount, 0);
      expect(thumbnail(0), findsNothing, reason: 'the gallery covers the list');
    });

    testWidgets('springs back at once when motion is reduced on the way', (
      tester,
    ) async {
      await pumpList(tester);
      await open(tester, 1);

      final gesture = await tester.startGesture(
        _pageSize.center(Offset.zero),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(const Offset(0, 60));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(scrimOpacity(tester), inExclusiveRange(0, 1));

      turnsReducedMotionOn.value = true;
      await tester.pump();
      await tester.pump();
      expect(shownImage(tester), rectCloseTo(_restingImage));
      expect(scrimOpacity(tester), 1);
      expect(tester.binding.transientCallbackCount, 0);
      expect(thumbnail(0), findsNothing, reason: 'the gallery covers the list');
    });

    testWidgets('leaves other mouse buttons and sideways mouse drags be', (
      tester,
    ) async {
      await pumpList(tester);
      await open(tester, 1);

      final secondary = await tester.startGesture(
        _pageSize.center(Offset.zero),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await secondary.moveBy(const Offset(0, 200));
      await tester.pump(const Duration(milliseconds: 16));
      expect(scrimOpacity(tester), 1);
      expect(shownImage(tester), rectCloseTo(_restingImage));
      await secondary.up();
      await tester.pumpAndSettle();
      expect(gallery, findsOneWidget);

      final sideways = await tester.startGesture(
        _pageSize.center(Offset.zero),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await sideways.moveBy(const Offset(-300, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await sideways.up();
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
      expect(scrimOpacity(tester), 1);
    });

    testWidgets('leaves two fingers on a trackpad to zoom', (tester) async {
      await pumpList(tester);
      await open(tester, 1);

      final trackpad = await tester.createGesture(
        kind: PointerDeviceKind.trackpad,
      );
      await trackpad.panZoomStart(_pageSize.center(Offset.zero));
      await tester.pump(const Duration(milliseconds: 16));
      for (var i = 1; i <= 10; i++) {
        await trackpad.panZoomUpdate(
          _pageSize.center(Offset.zero),
          pan: Offset(0, 20.0 * i),
        );
        await tester.pump(const Duration(milliseconds: 16));
        expect(scrimOpacity(tester), 1);
      }
      await trackpad.panZoomEnd();
      await tester.pumpAndSettle();

      expect(gallery, findsOneWidget);
      expect(scrimOpacity(tester), 1);
    });

    testWidgets('pans a zoomed image instead', (tester) async {
      await pumpList(tester);
      await open(tester, 1);
      await tester.tapAt(_pageSize.center(Offset.zero));
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(_pageSize.center(Offset.zero));
      await tester.pumpAndSettle();

      final gesture = await dragImage(tester, const Offset(0, 200));
      expect(scrimOpacity(tester), 1);
      await gesture.up();
      await tester.pumpAndSettle();

      expect(gallery, findsOneWidget);
    });
  });

  group('until the image is read', () {
    Finder flying(ui.Image picture) => find.descendant(
      of: gallery,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is RawImage && (widget.image?.isCloneOf(picture) ?? false),
      ),
    );

    /// A picture for the thumbnails, with no image read yet.
    Future<ui.Image> paintedPicture(WidgetTester tester) async {
      imageCache.clear();
      imageCache.clearLiveImages();
      final picture = (await tester.runAsync(() => createTestImage()))!;
      addTearDown(picture.dispose);
      return picture;
    }

    testWidgets('what the thumbnail shows is on its way', (tester) async {
      final picture = await paintedPicture(tester);
      await pumpList(tester, picture: picture);

      await startOpening(tester, 1);

      expect(flying(picture), findsOneWidget);
      expect(
        tester.getRect(flying(picture)),
        tester.getRect(
          find.descendant(
            of: gallery,
            matching: find.byType(InteractiveViewer),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(gallery, findsNothing);
    });

    testWidgets('what the thumbnail shows is there at once under reduced '
        'motion', (tester) async {
      final picture = await paintedPicture(tester);
      await pumpList(tester, picture: picture, reducesMotion: true);

      await startOpening(tester, 1);

      expect(flying(picture), findsOneWidget);
    });

    testWidgets('gives way to the image', (tester) async {
      final picture = await paintedPicture(tester);
      await pumpList(tester, picture: picture);
      await startOpening(tester, 1);

      await tester.runAsync(
        () => precacheImage(
          tester.widget<Image>(find.byType(Image)).image,
          tester.element(gallery),
        ),
      );
      await tester.pump();

      expect(flying(picture), findsNothing);
    });

    testWidgets('what the thumbnail shows stays for an image yet to be '
        'fetched', (tester) async {
      final picture = await paintedPicture(tester);
      await pumpList(tester, picture: picture, hasImagesAtHand: false);

      await startOpening(tester, 1);

      expect(flying(picture), findsOneWidget);
      expect(
        tester.getRect(flying(picture)),
        tester.getRect(
          find.descendant(
            of: gallery,
            matching: find.byType(InteractiveViewer),
          ),
        ),
      );
      expect(find.byIcon(Icons.image_outlined), findsNothing);

      await tester.pumpAndSettle();
      expect(flying(picture), findsOneWidget);
    });

    testWidgets('a placeholder is there for an image yet to be fetched that '
        'the thumbnail does not show', (tester) async {
      await pumpList(tester, hasImagesAtHand: false);

      await startOpening(tester, 1);

      expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    });

    testWidgets('nothing stands in for an older image loaded in its place', (
      tester,
    ) async {
      final picture = await paintedPicture(tester);
      final page = Completer<RoomMediaPage>();
      await pumpList(
        tester,
        imageCount: 1,
        pageSize: _widePageSize,
        picture: picture,
        loadPage: ({required anchorMessageId, required direction}) =>
            page.future,
      );
      await open(tester, 0);
      expect(flying(picture), findsOneWidget);

      await tester.tap(find.byIcon(Icons.chevron_left));
      page.complete(olderPage());
      await tester.pump();

      expect(find.text('1 / 2'), findsOneWidget);
      expect(flying(picture), findsNothing);
    });

    testWidgets('nothing stands in for an image paged to', (tester) async {
      final picture = await paintedPicture(tester);
      await pumpList(tester, picture: picture);
      await open(tester, 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();

      expect(flying(picture), findsNothing);
    });
  });

  group('the list', () {
    testWidgets('does not rebuild its thumbnails for the gallery', (
      tester,
    ) async {
      var builds = 0;
      await pumpList(tester, onThumbnailBuilt: () => builds++);
      final buildsBefore = builds;

      await open(tester, 1);
      final gesture = await dragImage(tester, const Offset(0, 80));
      await gesture.up();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(gallery, findsNothing);
      expect(builds, buildsBefore);
    });

    testWidgets('shows new and scrolled thumbnails without animating', (
      tester,
    ) async {
      await pumpList(tester, imageCount: 8);
      expect(tester.hasRunningAnimations, isFalse);

      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pump();

      expect(tester.hasRunningAnimations, isFalse);
      for (final element in find.byType(GalleryThumbnail).evaluate()) {
        expect(isGalleryThumbnailHidden(element.renderObject!), isFalse);
      }
    });
  });

  testWidgets('an image in the timeline is the thumbnail of its message', (
    tester,
  ) async {
    final thumbnails = GalleryThumbnails();
    const radius = BorderRadius.all(Radius.circular(16));
    final message = ChatMessage(
      id: r'$image',
      senderId: '@other:localhost',
      senderName: 'Other',
      body: '',
      content: const ImageContent(
        ChatImage(
          source: 'mxc://test/0',
          mimeType: 'image/png',
          size: 4096,
          width: 240,
          height: 180,
        ),
      ),
      timestamp: DateTime(2026),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: GalleryThumbnailScope(
              thumbnails: thumbnails,
              child: ImageMessageContent(
                roomId: _roomId,
                message: message,
                image: message.image!,
                imageSize: const Size(240, 180),
                imageBorderRadius: radius,
                bodyStyle: const TextStyle(),
                onOpenImage: (_) {},
              ),
            ),
          ),
        ),
      ),
    );

    final place = thumbnails.placeOf(message.id)!;
    expect(place.box, tester.getRect(find.byType(MessageImagePreview)));
    expect(place.visible, place.box);
    expect(place.fit, BoxFit.contain);
    expect(place.borderRadius, radius);
    expect(thumbnails.placeOf(r'$other'), isNull);
  });
}
