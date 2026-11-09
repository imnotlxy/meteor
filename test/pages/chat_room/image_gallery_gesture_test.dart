import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/message_image_repository.dart';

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

void main() {
  showMediaPreviews();
  useSilentNative();
  Future<void> pumpGallery(WidgetTester tester) async {
    tester.view.physicalSize = const Size(720, 1280);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    const roomId = '!gallery-gestures:test';
    const imageCount = 5;
    final repository = MessageImageRepository.instance;
    for (var i = 0; i < imageCount; i++) {
      MediaByteCache.instance.seedForTesting(
        repository.buildKey(roomId, 'mxc://test/$i'),
        _transparentPng,
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: imageGalleryForTesting(
          roomId: roomId,
          imageCount: imageCount,
          initialIndex: 2,
        ),
      ),
    );
    await tester.pump();
  }

  double largestImageScale(WidgetTester tester) => tester
      .widgetList<InteractiveViewer>(find.byType(InteractiveViewer))
      .map((viewer) => viewer.transformationController!.value)
      .map((matrix) => matrix.getMaxScaleOnAxis())
      .reduce(math.max);

  Offset galleryCenter(WidgetTester tester) =>
      tester.getCenter(find.byType(PageView));

  Future<void> spread(
    WidgetTester tester,
    TestGesture first,
    TestGesture second, {
    int steps = 12,
    double step = 10,
  }) async {
    for (var i = 0; i < steps; i++) {
      await first.moveBy(Offset(-step, 0));
      await second.moveBy(Offset(step, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Future<void> pinchOpen(WidgetTester tester) async {
    final center = galleryCenter(tester);
    final first = await tester.startGesture(
      center - const Offset(40, 0),
      pointer: 1,
    );
    final second = await tester.startGesture(
      center + const Offset(40, 0),
      pointer: 2,
    );
    await spread(tester, first, second);
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
  }

  testWidgets('pinches to zoom after the first finger already slid sideways', (
    tester,
  ) async {
    await pumpGallery(tester);
    final center = galleryCenter(tester);

    final first = await tester.startGesture(
      center - const Offset(40, 0),
      pointer: 1,
    );
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < 4; i++) {
      await first.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    final second = await tester.startGesture(
      center + const Offset(60, 0),
      pointer: 2,
    );
    await tester.pump(const Duration(milliseconds: 16));
    await spread(tester, first, second);
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    expect(find.text('3 / 5'), findsOneWidget);
    expect(largestImageScale(tester), greaterThan(1.5));
  });

  testWidgets('pinches to zoom when both fingers land together', (
    tester,
  ) async {
    await pumpGallery(tester);

    await pinchOpen(tester);

    expect(find.text('3 / 5'), findsOneWidget);
    expect(largestImageScale(tester), greaterThan(1.5));
  });

  testWidgets('pinches to zoom when only one finger moves sideways', (
    tester,
  ) async {
    await pumpGallery(tester);
    final center = galleryCenter(tester);

    final anchor = await tester.startGesture(
      center - const Offset(60, 0),
      pointer: 1,
    );
    final moving = await tester.startGesture(center, pointer: 2);
    for (var i = 0; i < 12; i++) {
      await moving.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await anchor.up();
    await moving.up();
    await tester.pumpAndSettle();

    expect(find.text('3 / 5'), findsOneWidget);
    expect(largestImageScale(tester), greaterThan(1.5));
  });

  testWidgets('a one-finger swipe turns the page when not zoomed', (
    tester,
  ) async {
    await pumpGallery(tester);

    await tester.dragFrom(galleryCenter(tester), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('4 / 5'), findsOneWidget);

    await tester.flingFrom(galleryCenter(tester), const Offset(150, 0), 1500);
    await tester.pumpAndSettle();
    expect(find.text('3 / 5'), findsOneWidget);
  });

  testWidgets('a swipe during the page animation catches the moving page', (
    tester,
  ) async {
    await pumpGallery(tester);

    await tester.flingFrom(galleryCenter(tester), const Offset(-150, 0), 1500);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.flingFrom(galleryCenter(tester), const Offset(150, 0), 1500);
    await tester.pumpAndSettle();

    expect(find.text('3 / 5'), findsOneWidget);
  });

  testWidgets('a short slow swipe settles back on the same page', (
    tester,
  ) async {
    await pumpGallery(tester);

    await tester.timedDragFrom(
      galleryCenter(tester),
      const Offset(-120, 0),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();

    expect(find.text('3 / 5'), findsOneWidget);
  });

  testWidgets('a mostly vertical drag does not turn the page', (tester) async {
    await pumpGallery(tester);

    await tester.dragFrom(galleryCenter(tester), const Offset(-60, 300));
    await tester.pumpAndSettle();

    expect(find.text('3 / 5'), findsOneWidget);
  });

  testWidgets('a one-finger drag pans a zoomed image instead of paging', (
    tester,
  ) async {
    await pumpGallery(tester);
    await pinchOpen(tester);
    final zoomedScale = largestImageScale(tester);

    await tester.timedDragFrom(
      galleryCenter(tester),
      const Offset(-80, 0),
      const Duration(milliseconds: 500),
    );
    await tester.pumpAndSettle();

    expect(find.text('3 / 5'), findsOneWidget);
    expect(largestImageScale(tester), moreOrLessEquals(zoomedScale));
  });

  testWidgets('dragging past the edge of a zoomed image turns the page', (
    tester,
  ) async {
    await pumpGallery(tester);
    await pinchOpen(tester);

    final gesture = await tester.startGesture(galleryCenter(tester));
    for (var i = 0; i < 60; i++) {
      await gesture.moveBy(const Offset(-20, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.text('4 / 5'), findsOneWidget);
    expect(largestImageScale(tester), 1);
  });

  testWidgets('double tap zooms in and a second double tap zooms back out', (
    tester,
  ) async {
    await pumpGallery(tester);
    final center = galleryCenter(tester);

    Future<void> doubleTap() async {
      await tester.tapAt(center);
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(center);
      await tester.pumpAndSettle();
    }

    await doubleTap();
    expect(largestImageScale(tester), greaterThan(1.5));

    await doubleTap();
    expect(largestImageScale(tester), 1);
    expect(find.text('3 / 5'), findsOneWidget);
  });
}
