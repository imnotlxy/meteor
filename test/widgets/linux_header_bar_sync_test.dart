import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/app_lock_gate.dart';
import 'package:meteor/pages/app_lock/app_lock_screen.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_route.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/linux_header_bar_sync.dart';
import 'package:meteor/widgets/snapshot_boundary.dart';

import '../support/fake_app_lock.dart';
import '../support/fake_header_bar.dart';
import '../support/media_previews.dart';
import '../support/silent_native.dart';

const _pin = '2580';

void main() {
  showMediaPreviews();
  useSilentNative();

  late FakeHeaderBar headerBar;
  late AppLockController appLock;
  final lockNavigatorKey = GlobalKey<NavigatorState>();
  final navigatorKey = GlobalKey<NavigatorState>();
  final screen = GlobalKey();

  setUp(() {
    headerBar = FakeHeaderBar();
    addTearDown(headerBar.dispose);
  });

  Future<void> pumpApp(
    WidgetTester tester, {
    required Widget home,
    bool locked = false,
  }) async {
    final store = MemoryAppLockStore();
    if (locked) {
      await createAppLockOn(store).setPin(_pin);
    }
    appLock = createAppLockOn(store);
    await appLock.load();
    await tester.pumpWidget(
      RepaintBoundary(
        key: screen,
        child: AppLockScope(
          controller: appLock,
          child: MaterialApp(
            navigatorKey: navigatorKey,
            theme: buildAppTheme(
              colorScheme: buildAppColorScheme(
                seedColor: Colors.teal,
                brightness: Brightness.light,
                usePureBackground: false,
              ),
              fonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
            ),
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => LinuxHeaderBarSync(
              isReady: true,
              child: AppLockGate(
                lockNavigatorKey: lockNavigatorKey,
                child: child!,
              ),
            ),
            home: home,
          ),
        ),
      ),
    );
    await pumpAndCatchUp(tester);
  }

  ColorScheme colorScheme(WidgetTester tester) =>
      Theme.of(tester.element(find.byType(AppLockGate))).colorScheme;

  void reduceMotion(WidgetTester tester) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }

  /// Pumps one frame after another while anything is animating and checks
  /// after each that the header bar has [expected] for that frame.
  Future<void> followFrames(
    WidgetTester tester,
    Matcher Function() expected,
  ) async {
    do {
      await pumpAndCatchUp(tester, const Duration(milliseconds: 16));
      expect(headerBar.background, expected());
    } while (tester.hasRunningAnimations);
  }

  /// The pixel the frame on screen shows in the middle of its top edge, at
  /// the screen's resolution, from a picture the test takes of all of it.
  Future<Color> screenTop(WidgetTester tester) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(screen),
    );
    final image = (await tester.runAsync(
      () => boundary.toImage(pixelRatio: tester.view.devicePixelRatio),
    ))!;
    addTearDown(image.dispose);
    final bytes = (await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.rawStraightRgba),
    ))!;
    final offset = image.width ~/ 2 * 4;
    return Color.fromARGB(
      bytes.getUint8(offset + 3),
      bytes.getUint8(offset),
      bytes.getUint8(offset + 1),
      bytes.getUint8(offset + 2),
    );
  }

  List<int> distinct(Iterable<Color> colors) =>
      colors.map((color) => color.toARGB32()).toSet().toList();

  Color appBarColor(WidgetTester tester, [Finder? appBar]) => tester
      .renderObject<RenderPhysicalModel>(
        find
            .descendant(
              of: appBar ?? find.byType(AppBar),
              matching: find.byType(PhysicalModel),
            )
            .first,
      )
      .color;

  group('scrolling under an app bar', () {
    const listKey = ValueKey('list');
    final page = Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView.builder(
        key: listKey,
        itemCount: 100,
        itemBuilder: (context, index) => ListTile(title: Text('Row $index')),
      ),
    );

    Color scrolledUnder(WidgetTester tester) {
      final colors = colorScheme(tester);
      return ElevationOverlay.applySurfaceTint(
        colors.surface,
        colors.surfaceTint,
        3,
      );
    }

    // The app bar changes its color in one frame, and the header bar with
    // it.
    testWidgets('tints the header bar with the app bar in the same frame, '
        'and back when scrolled to the top', (tester) async {
      await pumpApp(tester, home: page);
      final surface = colorScheme(tester).surface;
      expect(headerBar.backgrounds, [sameColor(surface)]);

      await tester.drag(find.byKey(listKey), const Offset(0, -300));
      await followFrames(tester, () => sameColor(appBarColor(tester)));

      expect(headerBar.background, sameColor(scrolledUnder(tester)));

      await tester.drag(find.byKey(listKey), const Offset(0, 600));
      await followFrames(tester, () => sameColor(appBarColor(tester)));

      expect(headerBar.background, sameColor(surface));
    });

    testWidgets('switches at once under reduced motion', (tester) async {
      reduceMotion(tester);
      await pumpApp(tester, home: page);

      await tester.drag(find.byKey(listKey), const Offset(0, -300));
      await pumpAndCatchUp(tester);
      await pumpAndCatchUp(tester, const Duration(milliseconds: 16));

      expect(headerBar.background, sameColor(scrolledUnder(tester)));
      await tester.pumpAndSettle();
      await headerBarCaughtUp(tester);
      expect(headerBar.backgrounds, [
        sameColor(colorScheme(tester).surface),
        sameColor(scrolledUnder(tester)),
      ]);
    });

    testWidgets('reads and sends nothing while the screen is still', (
      tester,
    ) async {
      await pumpApp(tester, home: page);
      await tester.drag(find.byKey(listKey), const Offset(0, -300));
      await tester.pumpAndSettle();
      await headerBarCaughtUp(tester);
      final sent = headerBar.backgrounds.length;

      expect(tester.binding.hasScheduledFrame, isFalse);
      for (var frame = 0; frame < 5; frame++) {
        tester.binding.scheduleFrame();
        await pumpAndCatchUp(tester);
      }

      expect(headerBar.backgrounds, hasLength(sent));
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });

  group('a dialog', () {
    final page = Scaffold(appBar: AppBar(title: const Text('Settings')));

    /// The barrier the dialog dims the screen with, at this frame, over the
    /// app bar.
    Matcher dimmedAppBar(WidgetTester tester) {
      final barrier = find.byType(ModalBarrier);
      final color = barrier.evaluate().length < 2
          ? null
          : tester.widget<ModalBarrier>(barrier.last).color;
      return paintedAs(
        Color.alphaBlend(color ?? Colors.transparent, appBarColor(tester)),
      );
    }

    testWidgets('dims the header bar with the screen, frame by frame, on the '
        'way in and out', (tester) async {
      await pumpApp(tester, home: page);
      final undimmed = appBarColor(tester);

      showDialog<void>(
        context: navigatorKey.currentContext!,
        builder: (context) => const AlertDialog(content: Text('Leave?')),
      );
      await followFrames(tester, () => dimmedAppBar(tester));
      final dimmed = headerBar.background;
      expect(dimmed, isNot(paintedAs(undimmed)));
      final wayIn = distinct(headerBar.backgrounds).length;
      expect(wayIn, greaterThan(4));

      navigatorKey.currentState!.pop();
      await followFrames(tester, () => dimmedAppBar(tester));

      expect(headerBar.background, sameColor(undimmed));
      expect(distinct(headerBar.backgrounds).length, greaterThan(wayIn + 2));
      // The screen dims, but not so far that the title would not stand out.
      expect(distinct(headerBar.foregrounds), [
        colorScheme(tester).onSurface.toARGB32(),
      ]);
    });
    testWidgets('catches up with the frames painted while it reads one', (
      tester,
    ) async {
      await pumpApp(tester, home: page);
      showDialog<void>(
        context: navigatorKey.currentContext!,
        builder: (context) => const AlertDialog(content: Text('Leave?')),
      );
      await pumpAndCatchUp(tester);
      final start = tester.binding.currentSystemFrameTimeStamp;

      // One frame after another with no turn of the event loop in between,
      // in which a read could be answered.
      for (var frame = 1; frame <= 3; frame++) {
        tester.binding
          ..handleBeginFrame(start + const Duration(milliseconds: 16) * frame)
          ..handleDrawFrame();
      }
      await headerBarCaughtUp(tester);

      expect(headerBar.background, dimmedAppBar(tester));
      expect(headerBar.background, isNot(sameColor(appBarColor(tester))));
    });
  });

  group('the image gallery', () {
    const roomId = '!header-bar:test';
    final png = Uint8List.fromList(const [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
      0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
      0x0B, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x60, 0x00, 0x02, 0x00,
      0x00, 0x05, 0x00, 0x01, 0x7A, 0x5E, 0xAB, 0x3F, 0x00, 0x00, 0x00, 0x00,
      0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ]);
    final page = Scaffold(appBar: AppBar(title: const Text('Media')));

    void openGallery() {
      MediaByteCache.instance.clear();
      MediaByteCache.instance.seedForTesting(
        MessageImageRepository.instance.buildKey(roomId, 'mxc://test/0'),
        png,
      );
      final navigator = navigatorKey.currentState!;
      navigator.push(
        GalleryRoute<void>(
          motion: Motion.of(navigator.context),
          builder: (context) => ImageGalleryPage(
            roomId: roomId,
            images: [
              GalleryImageItem(
                messageId: '0',
                imageSource: 'mxc://test/0',
                imageThumbnailSource: null,
                imageBlurhash: null,
                imageWidth: 400,
                imageHeight: 300,
                timestamp: DateTime(2026),
              ),
            ],
            initialIndex: 0,
            onSaveEditedImage: (_) async {},
          ),
        ),
      );
    }

    /// The gallery's scrim at this frame over the app bar of the page it
    /// was opened from.
    Matcher scrimmedAppBar(WidgetTester tester, Color appBar) {
      final scrim = find.descendant(
        of: find.byType(ImageGalleryPage),
        matching: find.byType(ColoredBox),
      );
      final color = scrim.evaluate().isEmpty
          ? Colors.transparent
          : tester.widget<ColoredBox>(scrim.first).color;
      return paintedAs(Color.alphaBlend(color, appBar));
    }

    testWidgets('darkens the header bar with its scrim, frame by frame, as '
        'it opens and closes', (tester) async {
      await pumpApp(tester, home: page);
      final appBar = appBarColor(tester);

      openGallery();
      await followFrames(tester, () => scrimmedAppBar(tester, appBar));
      final scrimmed = headerBar.background;
      expect(
        scrimmed,
        paintedAs(Color.alphaBlend(colorScheme(tester).scrim, appBar)),
      );
      final wayIn = distinct(headerBar.backgrounds).length;
      expect(wayIn, greaterThan(4));

      navigatorKey.currentState!.pop();
      await followFrames(tester, () => scrimmedAppBar(tester, appBar));

      expect(headerBar.background, sameColor(appBar));
      expect(distinct(headerBar.backgrounds).length, greaterThan(wayIn + 2));
      // The title and buttons turn light on the dark scrim and back.
      final colors = colorScheme(tester);
      expect(headerBar.foregrounds.first, sameColor(colors.onSurface));
      expect(
        headerBar.foregrounds,
        contains(sameColor(colors.onInverseSurface)),
      );
      expect(headerBar.foregrounds.last, sameColor(colors.onSurface));
      expect(headerBar.darks.first, isFalse);
      expect(headerBar.darks, contains(isTrue));
      expect(headerBar.darks.last, isFalse);
    });
  });

  group('page transitions', () {
    Widget pageWith(String title, Color Function(ColorScheme) color) => Builder(
      builder: (context) => Scaffold(
        appBar: AppBar(
          title: Text(title),
          backgroundColor: color(Theme.of(context).colorScheme),
        ),
      ),
    );

    testWidgets(
      'keep the header bar with what the default transition shows, frame by '
      'frame, on push and pop',
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      (tester) async {
        await pumpApp(
          tester,
          home: pageWith('Settings', (colors) => colors.tertiaryContainer),
        );
        final colors = colorScheme(tester);
        final from = colors.tertiaryContainer;
        final to = colors.surface;
        expect(headerBar.background, sameColor(from));

        Future<void> followTransition() async {
          do {
            await pumpAndCatchUp(tester, const Duration(milliseconds: 16));
            expect(headerBar.background, sameColor(await screenTop(tester)));
          } while (tester.hasRunningAnimations);
        }

        navigatorKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (context) =>
                pageWith('Account', (colors) => colors.surface),
          ),
        );
        await pumpAndCatchUp(tester);
        // The page comes in small and faded: the one it leaves is still
        // what meets the top edge.
        expect(headerBar.background, sameColor(from));
        final pushStart = headerBar.backgrounds.length;
        await followTransition();
        expect(headerBar.background, sameColor(to));
        // It fades in over the one it leaves before it covers the edge.
        expect(
          distinct(headerBar.backgrounds.sublist(pushStart)).length,
          greaterThan(3),
        );

        navigatorKey.currentState!.pop();
        await pumpAndCatchUp(tester);
        expect(headerBar.background, sameColor(to));
        final popStart = headerBar.backgrounds.length;
        await followTransition();
        expect(headerBar.background, sameColor(from));
        expect(headerBar.backgrounds.sublist(popStart), isNotEmpty);
      },
    );
  });

  group('unlocking', () {
    // The ground of a wide layout, which differs from the lock screen's.
    final home = Builder(
      builder: (context) => Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
        body: const Center(child: Text('Rooms')),
      ),
    );

    Future<void> enterPin(WidgetTester tester) async {
      for (final digit in _pin.split('')) {
        await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
        await pumpAndCatchUp(tester);
      }
      while (find.byType(AppLockScreen).evaluate().isNotEmpty) {
        await pumpAndCatchUp(tester, const Duration(milliseconds: 16));
      }
    }

    /// The lock screen's surface fading over the app's ground.
    Matcher fadingLockScreen(WidgetTester tester) {
      final colors = colorScheme(tester);
      final picture = find.descendant(
        of: find.byType(LeavingPicture),
        matching: find.byType(FadeTransition),
      );
      if (picture.evaluate().isEmpty) {
        return sameColor(colors.surfaceContainer);
      }
      final opacity = tester.widget<FadeTransition>(picture).opacity.value;
      return paintedAs(
        Color.alphaBlend(
          colors.surface.withValues(alpha: opacity),
          colors.surfaceContainer,
        ),
      );
    }

    testWidgets('takes the header bar from the lock screen to the app frame by '
        'frame', (tester) async {
      await pumpApp(tester, home: home, locked: true);
      final colors = colorScheme(tester);
      expect(headerBar.backgrounds, [sameColor(colors.surface)]);

      await enterPin(tester);
      expect(find.byType(LeavingPicture), findsOneWidget);
      expect(headerBar.background, isNot(sameColor(colors.surfaceContainer)));

      await followFrames(tester, () => fadingLockScreen(tester));

      expect(headerBar.background, sameColor(colors.surfaceContainer));
      expect(distinct(headerBar.backgrounds).length, greaterThan(3));
    });

    testWidgets('switches at once under reduced motion', (tester) async {
      reduceMotion(tester);
      await pumpApp(tester, home: home, locked: true);
      final colors = colorScheme(tester);

      await enterPin(tester);
      await tester.pumpAndSettle();
      await headerBarCaughtUp(tester);

      expect(headerBar.backgrounds, [
        sameColor(colors.surface),
        sameColor(colors.surfaceContainer),
      ]);
    });

    testWidgets('switches at once when motion is reduced on the way', (
      tester,
    ) async {
      await pumpApp(tester, home: home, locked: true);
      final colors = colorScheme(tester);
      await enterPin(tester);
      await pumpAndCatchUp(tester, const Duration(milliseconds: 100));
      expect(headerBar.background, isNot(sameColor(colors.surface)));
      expect(headerBar.background, isNot(sameColor(colors.surfaceContainer)));

      reduceMotion(tester);
      await pumpAndCatchUp(tester);

      expect(headerBar.background, sameColor(colors.surfaceContainer));
      final sent = headerBar.backgrounds.length;
      await tester.pumpAndSettle();
      await headerBarCaughtUp(tester);
      expect(headerBar.backgrounds, hasLength(sent));
    });
  });
}
