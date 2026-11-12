import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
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

/// Where a 400×300 image rests in the gallery of a [_pageSize] page.
const _restingImage = Rect.fromLTWH(0, 185, 360, 270);

const _headerHeight = 100.0;
const _thumbnailRadius = BorderRadius.all(Radius.circular(12));

/// A list of thumbnails under a header, each opening the gallery at its
/// image the way the chat room does.
class _ThumbnailList extends StatelessWidget {
  final GalleryThumbnails thumbnails;
  final int imageCount;

  /// How many of the images have a thumbnail in the list.
  final int thumbnailCount;
  final Size thumbnailSize;
  final BoxFit fit;
  final bool knowsImageSizes;
  final VoidCallback? onThumbnailBuilt;

  /// What the thumbnails paint, instead of a placeholder.
  final ui.Image? picture;

  const _ThumbnailList({
    required this.thumbnails,
    required this.imageCount,
    required this.thumbnailCount,
    required this.thumbnailSize,
    required this.fit,
    required this.knowsImageSizes,
    required this.onThumbnailBuilt,
    this.picture,
  });

  void _open(BuildContext context, int index) {
    Navigator.of(context).push(
      GalleryRoute<void>(
        motion: Motion.of(context),
        thumbnails: thumbnails,
        builder: (context) => ImageGalleryPage(
          roomId: _roomId,
          images: [
            for (var i = 0; i < imageCount; i++)
              GalleryImageItem(
                messageId: '$i',
                imageSource: 'mxc://test/$i',
                imageThumbnailSource: null,
                imageBlurhash: null,
                imageWidth: knowsImageSizes ? 400 : null,
                imageHeight: knowsImageSizes ? 300 : null,
                timestamp: DateTime(2026),
              ),
          ],
          initialIndex: index,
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
                  for (var i = 0; i < thumbnailCount; i++)
                    Align(
                      alignment: Alignment.topLeft,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 10, 0, 10),
                        child: GalleryThumbnail(
                          key: ValueKey('thumbnail$i'),
                          messageId: '$i',
                          fit: fit,
                          borderRadius: _thumbnailRadius,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _open(context, i),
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

  final gallery = find.byType(ImageGalleryPage);
  Finder thumbnail(int index) => find.byKey(ValueKey('thumbnail$index'));

  Future<void> pumpList(
    WidgetTester tester, {
    int imageCount = 3,
    int? thumbnailCount,
    Size thumbnailSize = const Size(200, 150),
    BoxFit fit = BoxFit.contain,
    bool knowsImageSizes = true,
    bool reducesMotion = false,
    VoidCallback? onThumbnailBuilt,
    ui.Image? picture,
  }) async {
    tester.view.physicalSize = _pageSize * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final repository = MessageImageRepository.instance;
    for (var i = 0; i < imageCount; i++) {
      MediaByteCache.instance.seedForTesting(
        repository.buildKey(_roomId, 'mxc://test/$i'),
        _transparentPng,
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reducesMotion),
          child: child!,
        ),
        home: _ThumbnailList(
          thumbnails: GalleryThumbnails(),
          imageCount: imageCount,
          thumbnailCount: thumbnailCount ?? imageCount,
          thumbnailSize: thumbnailSize,
          fit: fit,
          knowsImageSizes: knowsImageSizes,
          onThumbnailBuilt: onThumbnailBuilt,
          picture: picture,
        ),
      ),
    );
  }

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

  /// Where the gallery draws its 400×300 image.
  Rect shownImage(WidgetTester tester) {
    final page = tester.getRect(
      find.descendant(of: gallery, matching: find.byType(InteractiveViewer)),
    );
    final scale = page.width / _pageSize.width;
    return Rect.fromLTWH(
      page.left + _restingImage.left * scale,
      page.top + _restingImage.top * scale,
      _restingImage.width * scale,
      _restingImage.height * scale,
    );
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
      await pumpList(tester, knowsImageSizes: false);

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
      expect(shownImage(tester), rectCloseTo(_restingImage));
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
