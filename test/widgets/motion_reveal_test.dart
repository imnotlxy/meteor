import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/motion_reveal.dart';

const _bannerKey = Key('banner');

Widget _host({
  required bool isShown,
  bool reducedMotion = false,
  RevealPace pace = RevealPace.banner,
  VoidCallback? onTap,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Column(
      children: [
        MotionReveal(
          pace: pace,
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

void main() {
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
}
