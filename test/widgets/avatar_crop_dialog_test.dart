import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/services/avatar_crop.dart';
import 'package:meteor/widgets/avatar_crop_dialog.dart';

void _expectRegion(AvatarCropRegion? actual, AvatarCropRegion expected) {
  expect(actual, isNotNull);
  final region = actual!;
  expect(region.left, closeTo(expected.left, 1e-9));
  expect(region.top, closeTo(expected.top, 1e-9));
  expect(region.width, closeTo(expected.width, 1e-9));
  expect(region.height, closeTo(expected.height, 1e-9));
}

void main() {
  group('crop geometry', () {
    const imageSize = Size(400, 200);

    test('starts with the largest centred square', () {
      _expectRegion(
        AvatarCropGeometry.centered(imageSize).region,
        const AvatarCropRegion(left: 0.25, top: 0, width: 0.5, height: 1),
      );
    });

    test('pans with the finger and stops at the image edge', () {
      final geometry = AvatarCropGeometry.centered(imageSize);

      // A 100 px crop square shows 200 image pixels, so each screen pixel
      // moves the crop by two image pixels the other way.
      _expectRegion(
        geometry.panned(const Offset(20, 0), 100).region,
        const AvatarCropRegion(left: 0.15, top: 0, width: 0.5, height: 1),
      );
      _expectRegion(
        geometry.panned(const Offset(-500, 300), 100).region,
        const AvatarCropRegion(left: 0.5, top: 0, width: 0.5, height: 1),
      );
    });

    test('zooms about the focal point within its limits', () {
      final geometry = AvatarCropGeometry.centered(imageSize);

      final zoomedOnCentre = geometry.zoomed(2, Offset.zero, 100);
      _expectRegion(
        zoomedOnCentre.region,
        const AvatarCropRegion(
          left: 0.375,
          top: 0.25,
          width: 0.25,
          height: 0.5,
        ),
      );

      // The image point under the top-left corner of the crop stays there.
      final zoomedOnCorner = geometry.zoomed(2, const Offset(-50, -50), 100);
      _expectRegion(
        zoomedOnCorner.region,
        const AvatarCropRegion(left: 0.25, top: 0, width: 0.25, height: 0.5),
      );

      expect(geometry.zoomed(0.5, Offset.zero, 100).zoom, 1);
      expect(geometry.zoomed(100, Offset.zero, 100).zoom, 6);
    });

    test('draws the image so the kept square fills the crop', () {
      final geometry = AvatarCropGeometry.centered(imageSize);
      final cropRect = const Offset(10, 10) & const Size(100, 100);

      expect(
        geometry.imageRect(cropRect),
        const Offset(-40, 10) & const Size(200, 100),
      );
    });
  });

  group('crop dialog', () {
    late ui.Image image;

    setUpAll(() async {
      image = await createTestImage(width: 400, height: 200);
    });

    Future<Future<AvatarCropRegion?>> open(
      WidgetTester tester, {
      TargetPlatform platform = TargetPlatform.linux,
      bool isAnimated = false,
      ui.Image? shown,
    }) async {
      late Future<AvatarCropRegion?> result;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: ThemeData(platform: platform),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => result = showAvatarCropDialog(
                context,
                image: shown ?? image,
                isAnimated: isAnimated,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return result;
    }

    Finder viewport() => find.bySemanticsLabel('Avatar preview');

    testWidgets('is a dialog on desktop and keeps the centred square', (
      tester,
    ) async {
      final result = await open(tester);

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Crop avatar'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      _expectRegion(
        await result,
        const AvatarCropRegion(left: 0.25, top: 0, width: 0.5, height: 1),
      );
    });

    testWidgets('is full screen on phones', (tester) async {
      final result = await open(tester, platform: TargetPlatform.android);

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(AppBar), findsOneWidget);
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();

      expect(await result, isNull);
    });

    testWidgets('keeps painting while it closes after the caller let go of '
        'the image', (tester) async {
      final callersImage = image.clone();
      final result = await open(tester, shown: callersImage);

      await tester.tap(find.text('Done'));
      await tester.pump();
      await result;
      callersImage.dispose();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('cancelling keeps nothing', (tester) async {
      final result = await open(tester);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(await result, isNull);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('dragging and scrolling move and zoom the crop', (
      tester,
    ) async {
      final result = await open(tester);

      await tester.drag(viewport(), const Offset(-40, 0));
      await tester.pumpAndSettle();
      final centre = tester.getCenter(viewport());
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(centre));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -240)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      final region = await result;
      expect(region, isNotNull);
      expect(region!.width, closeTo(0.25, 1e-9));
      expect(region.left, greaterThan(0.375));
    });

    testWidgets('the slider zooms', (tester) async {
      final result = await open(tester);

      await tester.tap(find.byTooltip('Zoom in'));
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(find.byType(Slider)).value, 1.25);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      expect((await result)!.width, closeTo(0.4, 1e-9));
    });

    testWidgets('says an animated image loses its animation', (tester) async {
      await open(tester, isAnimated: true);

      expect(find.textContaining('first frame'), findsOneWidget);
    });
  });
}
