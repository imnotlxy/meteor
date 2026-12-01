import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import '../support/animation_controller_watch.dart';
import '../support/app_harness.dart';

const _bannerKey = Key('banner');

Widget _host({
  required bool isShown,
  bool reducedMotion = false,
  RevealPace pace = RevealPace.banner,
  VoidCallback? onTap,
  VoidCallback? onResize,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Column(
      children: [
        MotionReveal(
          pace: pace,
          onResize: onResize,
          child: isShown
              ? GestureDetector(
                  key: _bannerKey,
                  behavior: HitTestBehavior.opaque,
                  onTap: onTap,
                  child: const SizedBox(width: 200, height: 40),
                )
              : null,
        ),
        const Expanded(child: SizedBox.expand(key: Key('below'))),
      ],
    ),
  ),
);

double _height(WidgetTester tester) =>
    tester.getSize(find.byType(MotionReveal)).height;

double _opacity(WidgetTester tester) => tester
    .widget<FadeTransition>(
      find.descendant(
        of: find.byType(MotionReveal),
        matching: find.byType(FadeTransition),
      ),
    )
    .opacity
    .value;

/// Whether it rests: with no animation of its own, so that many of them at
/// rest hold no controllers and no tickers.
bool _rests(WidgetTester tester) => identical(
  tester
      .widget<FadeTransition>(
        find.descendant(
          of: find.byType(MotionReveal),
          matching: find.byType(FadeTransition),
        ),
      )
      .opacity,
  kAlwaysCompleteAnimation,
);

void main() {
  testWidgets('holds no animation at rest, shown from the start or after it '
      'opened', (tester) async {
    await tester.pumpWidget(_host(isShown: true));
    expect(_rests(tester), isTrue);

    await tester.pumpWidget(_host(isShown: false));
    await tester.pumpAndSettle();
    expect(find.byKey(_bannerKey), findsNothing);
    await tester.pumpWidget(_host(isShown: true));
    await tester.pump(const Duration(milliseconds: 60));
    expect(_rests(tester), isFalse);
    await tester.pumpAndSettle();
    expect(_rests(tester), isTrue);
  });

  testWidgets('inline content opens over a short step and closes a step '
      'sooner, and tells of every frame its height changes', (tester) async {
    var resizes = 0;
    await tester.pumpWidget(
      _host(isShown: false, pace: RevealPace.inline, onResize: () => resizes++),
    );
    await tester.pumpWidget(
      _host(isShown: true, pace: RevealPace.inline, onResize: () => resizes++),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(_height(tester), inExclusiveRange(0, 40));
    expect(resizes, greaterThan(0));
    final resizesHalfway = resizes;
    await tester.pump(const Duration(milliseconds: 99));
    expect(_height(tester), lessThan(40));
    expect(resizes, greaterThan(resizesHalfway));
    await tester.pump(const Duration(milliseconds: 1));
    expect(_height(tester), 40);
    await tester.pump(const Duration(milliseconds: 1));
    final resizesAtRest = resizes;
    await tester.pump(const Duration(milliseconds: 100));
    expect(resizes, resizesAtRest);

    await tester.pumpWidget(
      _host(isShown: false, pace: RevealPace.inline, onResize: () => resizes++),
    );
    await tester.pump(const Duration(milliseconds: 149));
    expect(_height(tester), greaterThan(0));
    await tester.pump(const Duration(milliseconds: 2));
    await tester.pump();
    expect(_height(tester), 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what is there from the start is simply shown', (tester) async {
    await tester.pumpWidget(_host(isShown: true));

    expect(_height(tester), 40);
    expect(_opacity(tester), 1);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what appears takes its room over a medium step while it '
      'fades in, and keeps its own size meanwhile', (tester) async {
    await tester.pumpWidget(_host(isShown: false));
    expect(_height(tester), 0);

    await tester.pumpWidget(_host(isShown: true));
    expect(_height(tester), 0);
    await tester.pump(const Duration(milliseconds: 60));
    expect(_height(tester), inExclusiveRange(0, 40));
    expect(_opacity(tester), inExclusiveRange(0, 1));
    expect(tester.getSize(find.byKey(_bannerKey)), const Size(200, 40));
    expect(
      tester.getTopLeft(find.byKey(const Key('below'))).dy,
      _height(tester),
    );

    await tester.pump(const Duration(milliseconds: 189));
    expect(_height(tester), lessThan(40));
    await tester.pump(const Duration(milliseconds: 1));
    expect(_height(tester), 40);
    expect(_opacity(tester), 1);
    await tester.pump(const Duration(milliseconds: 1));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what goes away stays while it closes, a step sooner, and '
      'no longer answers', (tester) async {
    var taps = 0;
    await tester.pumpWidget(_host(isShown: true, onTap: () => taps++));
    await tester.tap(find.byKey(_bannerKey));
    expect(taps, 1);

    await tester.pumpWidget(_host(isShown: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(_height(tester), inExclusiveRange(0, 40));
    expect(_opacity(tester), inExclusiveRange(0, 1));
    await tester.tap(find.byKey(_bannerKey), warnIfMissed: false);
    expect(taps, 1);

    await tester.pump(const Duration(milliseconds: 99));
    expect(find.byKey(_bannerKey), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2));
    await tester.pump();
    expect(find.byKey(_bannerKey), findsNothing);
    expect(_height(tester), 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what comes back while it closes opens again from where it '
      'was', (tester) async {
    await tester.pumpWidget(_host(isShown: true));
    await tester.pumpWidget(_host(isShown: false));
    await tester.pump(const Duration(milliseconds: 100));
    final closing = _height(tester);

    await tester.pumpWidget(_host(isShown: true));
    await tester.pump(const Duration(milliseconds: 16));
    expect(_height(tester), greaterThan(closing));
    await tester.pumpAndSettle();
    expect(_height(tester), 40);
    expect(find.byKey(_bannerKey), findsOneWidget);
  });

  testWidgets('holds an animation only while it opens or closes', (
    tester,
  ) async {
    final controllers = AnimationControllerWatch();
    addTearDown(controllers.dispose);
    await tester.pumpWidget(_host(isShown: true));
    await tester.pumpWidget(_host(isShown: false));
    await tester.pump(const Duration(milliseconds: 60));
    expect(controllers.undisposed, hasLength(1));
    await tester.pumpAndSettle();
    expect(controllers.undisposed, isEmpty);

    await tester.pumpWidget(_host(isShown: true));
    await tester.pump(const Duration(milliseconds: 60));
    expect(controllers.undisposed, hasLength(1));
    await tester.pumpAndSettle();
    expect(controllers.undisposed, isEmpty);
    expect(_opacity(tester), 1);
    expect(_height(tester), 40);
  });

  testWidgets('a strip is a step faster than a banner', (tester) async {
    await tester.pumpWidget(_host(isShown: false, pace: RevealPace.strip));
    await tester.pumpWidget(_host(isShown: true, pace: RevealPace.strip));
    await tester.pump(const Duration(milliseconds: 199));
    expect(_height(tester), lessThan(40));
    await tester.pump(const Duration(milliseconds: 1));
    expect(_height(tester), 40);

    await tester.pumpWidget(_host(isShown: false, pace: RevealPace.strip));
    await tester.pump(const Duration(milliseconds: 149));
    expect(find.byKey(_bannerKey), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2));
    await tester.pump();
    expect(find.byKey(_bannerKey), findsNothing);
  });

  testWidgets('a notice opens and closes as fast as a strip, in place', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: false, pace: RevealPace.notice));
    await tester.pumpWidget(_host(isShown: true, pace: RevealPace.notice));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_height(tester), closeTo(40 * Easing.standard.transform(0.5), 0.01));
    expect(_opacity(tester), closeTo(Easing.standard.transform(0.5), 0.01));
    await tester.pump(const Duration(milliseconds: 101));
    expect(_height(tester), 40);

    await tester.pumpWidget(_host(isShown: false, pace: RevealPace.notice));
    await tester.pump(const Duration(milliseconds: 75));
    expect(
      _height(tester),
      closeTo(40 * (1 - Easing.standard.transform(0.5)), 0.01),
    );
    await tester.pump(const Duration(milliseconds: 76));
    await tester.pump();
    expect(find.byKey(_bannerKey), findsNothing);
  });

  testWidgets('under reduced motion it opens and closes at once', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    await tester.pumpWidget(_host(isShown: true, reducedMotion: true));
    expect(_height(tester), 40);
    expect(_opacity(tester), 1);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    expect(find.byKey(_bannerKey), findsNothing);
    expect(_height(tester), 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reducing motion while it opens shows it in full at once', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: false));
    await tester.pumpWidget(_host(isShown: true));
    await tester.pump(const Duration(milliseconds: 60));
    expect(_height(tester), inExclusiveRange(0, 40));

    await tester.pumpWidget(_host(isShown: true, reducedMotion: true));
    expect(_height(tester), 40);
    expect(_opacity(tester), 1);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('reducing motion while it closes removes it at once', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: true));
    await tester.pumpWidget(_host(isShown: false));
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(_bannerKey), findsOneWidget);

    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    expect(find.byKey(_bannerKey), findsNothing);
    expect(_height(tester), 0);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('what was shown at once stays as it is when motion is back', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    await tester.pumpWidget(_host(isShown: true, reducedMotion: true));

    await tester.pumpWidget(_host(isShown: true));
    expect(_height(tester), 40);
    expect(_opacity(tester), 1);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('at rest, open or closed, it holds no animation', (tester) async {
    await tester.pumpWidget(_host(isShown: false));
    await tester.pumpWidget(_host(isShown: true));
    await tester.pump(Durations.short2);
    expect(_rests(tester), isFalse);
    await tester.pump(Durations.medium1);
    expect(_rests(tester), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('tells once what left has closed over, and not before', (
    tester,
  ) async {
    var closed = 0;
    Widget host({required bool isShown, bool reducedMotion = false}) =>
        MediaQuery(
          data: MediaQueryData(disableAnimations: reducedMotion),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              children: [
                MotionReveal(
                  onClosed: () => closed++,
                  child: isShown ? const SizedBox(height: 40) : null,
                ),
              ],
            ),
          ),
        );
    await tester.pumpWidget(host(isShown: true));
    await tester.pumpWidget(host(isShown: false));
    await tester.pump(Durations.short3);
    expect(closed, 0);
    await tester.pump(Durations.short3);
    expect(closed, 1);

    await tester.pumpWidget(host(isShown: true));
    await tester.pump(Durations.medium2);
    expect(closed, 1);
  });

  testWidgets('inline content that closes tells of every frame it shrinks '
      'and then once that it has closed', (tester) async {
    final heights = <double>[];
    var closed = 0;
    Widget host({required bool isShown}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Column(
        children: [
          MotionReveal(
            pace: RevealPace.inline,
            onResize: () => heights.add(closed.toDouble()),
            onClosed: () => closed++,
            child: isShown ? const SizedBox(height: 40) : null,
          ),
        ],
      ),
    );
    await tester.pumpWidget(host(isShown: true));
    await tester.pumpWidget(host(isShown: false));
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(heights.length, greaterThanOrEqualTo(5));
    expect(closed, 0);

    await tester.pump(Durations.short3);
    expect(closed, 1);
    // Every resize came before the close was told of.
    expect(heights, everyElement(0));
    final told = heights.length;
    await tester.pump(Durations.short3);
    expect(heights, hasLength(told));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('does not tell of a close that did not run its course', (
    tester,
  ) async {
    var closed = 0;
    final reduced = ValueNotifier(false);
    Widget host({required bool isShown, bool isThere = true}) =>
        ValueListenableBuilder(
          valueListenable: reduced,
          builder: (context, reducedMotion, _) => MediaQuery(
            data: MediaQueryData(disableAnimations: reducedMotion),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Column(
                children: [
                  if (isThere)
                    MotionReveal(
                      onClosed: () => closed++,
                      child: isShown ? const SizedBox(height: 40) : null,
                    ),
                ],
              ),
            ),
          ),
        );

    // Back before it closed.
    await tester.pumpWidget(host(isShown: true));
    await tester.pumpWidget(host(isShown: false));
    await tester.pump(Durations.short2);
    await tester.pumpWidget(host(isShown: true));
    await tester.pump(Durations.medium2);
    expect(closed, 0);

    // Gone itself while it closed.
    await tester.pumpWidget(host(isShown: false));
    await tester.pump(Durations.short2);
    await tester.pumpWidget(host(isShown: false, isThere: false));
    await tester.pump(Durations.medium2);
    expect(closed, 0);

    // Motion reduced while it closed.
    await tester.pumpWidget(host(isShown: true));
    await tester.pumpWidget(host(isShown: false));
    await tester.pump(Durations.short2);
    reduced.value = true;
    await tester.pump();
    expect(
      find.byWidgetPredicate((w) => w is SizedBox && w.height == 40),
      findsNothing,
    );
    await tester.pump(Durations.medium2);
    expect(closed, 0);

    // Motion reduced from the start.
    await tester.pumpWidget(host(isShown: true));
    await tester.pumpWidget(host(isShown: false));
    await tester.pump(Durations.medium2);
    expect(closed, 0);

    // And once it runs its course, it tells once.
    reduced.value = false;
    await tester.pumpWidget(host(isShown: true));
    await tester.pumpWidget(host(isShown: false));
    await tester.pump(Durations.medium2);
    await tester.pump(Durations.medium2);
    expect(closed, 1);
  });

  group('what goes away while it holds the focus', () {
    late int presses;
    late FocusNode below;

    Widget page({required bool isShown}) => testApp(
      home: Column(
        children: [
          MotionReveal(
            child: isShown
                ? TextButton(
                    onPressed: () => presses++,
                    child: const Text('Verify again'),
                  )
                : null,
          ),
          TextButton(
            focusNode: below,
            onPressed: () {},
            child: const Text('Below'),
          ),
        ],
      ),
    );

    setUp(() {
      presses = 0;
      below = FocusNode();
      addTearDown(below.dispose);
    });

    Future<FocusNode> focusBanner(WidgetTester tester) async {
      await tester.pumpWidget(page(isShown: true));
      final node = Focus.of(tester.element(find.text('Verify again')));
      node.requestFocus();
      await tester.pump();
      expect(node.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(presses, 1);
      return node;
    }

    testWidgets('gives the focus up and is not pressed by the keyboard', (
      tester,
    ) async {
      final node = await focusBanner(tester);

      await tester.pumpWidget(page(isShown: false));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Verify again'), findsOneWidget);
      expect(node.hasFocus, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(presses, 1);
    });

    testWidgets('is passed over by the tab key', (tester) async {
      final node = await focusBanner(tester);

      await tester.pumpWidget(page(isShown: false));
      await tester.pump(const Duration(milliseconds: 50));
      for (var step = 0; step < 3; step++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(node.hasFocus, isFalse);
        expect(below.hasPrimaryFocus, isTrue);
      }
    });

    testWidgets('is not there for a screen reader', (tester) async {
      final semantics = tester.ensureSemantics();
      List<String> readLabels() => [
        for (final node in tester.semantics.simulatedAccessibilityTraversal())
          node.label,
      ];
      await focusBanner(tester);
      expect(readLabels(), ['Verify again', 'Below']);

      await tester.pumpWidget(page(isShown: false));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Verify again'), findsOneWidget);
      expect(readLabels(), ['Below']);
      semantics.dispose();
    });
  });

  testWidgets('rests without an animation of its own once it is open or '
      'closed', (tester) async {
    bool rests() =>
        find
            .byType(FadeTransition)
            .evaluate()
            .every(
              (element) => identical(
                (element.widget as FadeTransition).opacity,
                kAlwaysCompleteAnimation,
              ),
            ) &&
        !tester.binding.hasScheduledFrame;

    await tester.pumpWidget(_host(isShown: true));
    expect(rests(), isTrue);

    await tester.pumpWidget(_host(isShown: false));
    expect(rests(), isFalse);
    await tester.pumpAndSettle();
    expect(find.byKey(_bannerKey), findsNothing);
    expect(rests(), isTrue);

    await tester.pumpWidget(_host(isShown: true));
    await tester.pumpAndSettle();
    expect(_height(tester), 40);
    expect(rests(), isTrue);
  });

  testWidgets('what follows keeps the focus while it opens', (tester) async {
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    Widget host({required bool isShown}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Column(
        children: [
          MotionReveal(
            pace: RevealPace.strip,
            child: isShown ? const SizedBox(height: 40) : null,
          ),
          Focus(
            focusNode: focusNode,
            child: const SizedBox(width: 100, height: 40),
          ),
        ],
      ),
    );

    await tester.pumpWidget(host(isShown: false));
    focusNode.requestFocus();
    await tester.pump();
    final top = tester.getTopLeft(find.byType(Focus).last).dy;

    await tester.pumpWidget(host(isShown: true));
    await tester.pump(const Duration(milliseconds: 100));
    expect(focusNode.hasFocus, isTrue);
    expect(
      tester.getTopLeft(find.byType(Focus).last).dy,
      inExclusiveRange(top, top + 40),
    );
    await tester.pumpAndSettle();
    expect(focusNode.hasFocus, isTrue);
    expect(tester.getTopLeft(find.byType(Focus).last).dy, top + 40);
  });
}
