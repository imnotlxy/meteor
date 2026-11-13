import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/motion_presence.dart';

const _childKey = Key('child');
const _enter = Durations.short3;
const _exit = Durations.short2;

Widget _host({
  required bool isShown,
  bool reducedMotion = false,
  String label = 'a',
  bool appears = false,
  VoidCallback? onTap,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Center(
      child: Builder(
        builder: (context) {
          final isReduced = MediaQuery.disableAnimationsOf(context);
          return MotionPresence(
            enter: isReduced ? Duration.zero : _enter,
            exit: isReduced ? Duration.zero : _exit,
            hiddenScale: 0.6,
            appears: appears,
            child: isShown
                ? GestureDetector(
                    key: _childKey,
                    onTap: onTap,
                    child: SizedBox(
                      width: 40,
                      height: 20,
                      child: Text(label, semanticsLabel: 'badge $label'),
                    ),
                  )
                : null,
          );
        },
      ),
    ),
  ),
);

double _opacity(WidgetTester tester) => tester
    .widget<FadeTransition>(
      find.descendant(
        of: find.byType(MotionPresence),
        matching: find.byType(FadeTransition),
      ),
    )
    .opacity
    .value;

double _scale(WidgetTester tester) => tester
    .widget<ScaleTransition>(
      find.descendant(
        of: find.byType(MotionPresence),
        matching: find.byType(ScaleTransition),
      ),
    )
    .scale
    .value;

/// Whether it rests: with no animation of its own, so that a list of badges
/// at rest holds no controllers and no tickers.
bool _rests(WidgetTester tester) =>
    identical(
      tester
          .widget<FadeTransition>(
            find.descendant(
              of: find.byType(MotionPresence),
              matching: find.byType(FadeTransition),
            ),
          )
          .opacity,
      kAlwaysCompleteAnimation,
    ) &&
    identical(
      tester
          .widget<ScaleTransition>(
            find.descendant(
              of: find.byType(MotionPresence),
              matching: find.byType(ScaleTransition),
            ),
          )
          .scale,
      kAlwaysCompleteAnimation,
    );

void main() {
  testWidgets('what is there from the start is simply shown', (tester) async {
    await tester.pumpWidget(_host(isShown: true));

    expect(_opacity(tester), 1);
    expect(_scale(tester), 1);
    expect(_rests(tester), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what is made to appear grows and fades in from the start', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: true, appears: true));
    expect(_opacity(tester), 0);
    expect(_scale(tester), 0.6);

    await tester.pump(_enter ~/ 2);
    expect(_opacity(tester), inExclusiveRange(0.5, 1));
    expect(_scale(tester), inExclusiveRange(0.6, 1));

    await tester.pump(_enter ~/ 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(_opacity(tester), 1);
    expect(_rests(tester), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what is made to appear under reduced motion is simply shown', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(isShown: true, appears: true, reducedMotion: true),
    );

    expect(_opacity(tester), 1);
    expect(_scale(tester), 1);
    expect(_rests(tester), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what appears grows and fades in over the enter step', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: false));
    expect(find.byKey(_childKey), findsNothing);

    await tester.pumpWidget(_host(isShown: true));
    expect(_opacity(tester), 0);
    expect(_scale(tester), 0.6);

    await tester.pump(_enter ~/ 2);
    final opacity = _opacity(tester);
    final scale = _scale(tester);
    expect(opacity, inExclusiveRange(0, 1));
    expect(scale, inExclusiveRange(0.6, 1));
    // Decelerating: more than half the way at half the time.
    expect(opacity, greaterThan(0.5));
    expect(scale, closeTo(0.6 + 0.4 * opacity, 1e-9));

    expect(_rests(tester), isFalse);

    await tester.pump(_enter ~/ 2);
    expect(_opacity(tester), 1);
    expect(_scale(tester), 1);
    await tester.pump(const Duration(milliseconds: 1));
    expect(_rests(tester), isTrue, reason: 'it lets go of its animation');
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what leaves shrinks and fades out over the shorter exit step, '
      'out of reach, and is gone after', (tester) async {
    final semantics = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(_host(isShown: true, onTap: () => taps++));
    expect(find.semantics.byLabel('badge a'), findsOne);

    await tester.pumpWidget(_host(isShown: false, onTap: () => taps++));
    await tester.pump(_exit ~/ 2);
    expect(find.byKey(_childKey), findsOneWidget);
    final opacity = _opacity(tester);
    expect(opacity, inExclusiveRange(0, 1));
    // Accelerating: less than half the way at half the time.
    expect(opacity, greaterThan(0.5));
    expect(_scale(tester), inExclusiveRange(0.6, 1));
    expect(find.semantics.byLabel('badge a'), findsNothing);
    await tester.tap(find.byKey(_childKey), warnIfMissed: false);
    expect(taps, 0);

    await tester.pump(_exit ~/ 2);
    expect(_opacity(tester), 0);
    expect(_scale(tester), 0.6);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.byKey(_childKey), findsNothing);
    expect(tester.getSize(find.byType(MotionPresence)), Size.zero);
    expect(tester.binding.hasScheduledFrame, isFalse);
    semantics.dispose();
  });

  testWidgets('a new child while it shows takes the place of the old at once', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: true, label: '3'));
    await tester.pumpWidget(_host(isShown: true, label: '50'));

    expect(find.text('50'), findsOneWidget);
    expect(_opacity(tester), 1);
    expect(_scale(tester), 1);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('new children on the way in keep it going instead of starting '
      'over', (tester) async {
    await tester.pumpWidget(_host(isShown: false));
    await tester.pumpWidget(_host(isShown: true, label: '1'));
    var last = 0.0;
    for (var count = 2; count < 10; count++) {
      await tester.pump(_enter ~/ 10);
      await tester.pumpWidget(_host(isShown: true, label: '$count'));
      final opacity = _opacity(tester);
      expect(opacity, greaterThan(last));
      last = opacity;
    }
    await tester.pump(_enter ~/ 5);
    expect(_opacity(tester), 1);
    expect(find.text('9'), findsOneWidget);
  });

  testWidgets('turning back halfway goes on from where it is', (tester) async {
    await tester.pumpWidget(_host(isShown: true));
    await tester.pumpWidget(_host(isShown: false));
    await tester.pump(_exit ~/ 2);
    final leftHalfway = _opacity(tester);

    await tester.pumpWidget(_host(isShown: true));
    expect(_opacity(tester), leftHalfway);
    await tester.pump(const Duration(milliseconds: 16));
    expect(_opacity(tester), greaterThan(leftHalfway));
    await tester.pump(_enter);
    expect(_opacity(tester), 1);
  });

  testWidgets('under reduced motion it comes and goes at once', (tester) async {
    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    await tester.pumpWidget(_host(isShown: true, reducedMotion: true));
    expect(_opacity(tester), 1);
    expect(_scale(tester), 1);
    expect(_rests(tester), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    expect(find.byKey(_childKey), findsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('reduced motion on the way ends it where it was going', (
    tester,
  ) async {
    await tester.pumpWidget(_host(isShown: true));
    await tester.pumpWidget(_host(isShown: false));
    await tester.pump(_exit ~/ 2);

    await tester.pumpWidget(_host(isShown: false, reducedMotion: true));
    expect(find.byKey(_childKey), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('what leaves lets go of the focus and cannot take it again', (
    tester,
  ) async {
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    var presses = 0;
    Widget host({required bool isShown}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: MotionPresence(
          enter: _enter,
          exit: _exit,
          child: isShown
              ? Focus(
                  focusNode: focusNode,
                  onKeyEvent: (node, event) {
                    presses++;
                    return KeyEventResult.handled;
                  },
                  child: const SizedBox(width: 40, height: 20),
                )
              : null,
        ),
      ),
    );
    await tester.pumpWidget(host(isShown: true));
    focusNode.requestFocus();
    await tester.pump();
    expect(focusNode.hasFocus, isTrue);

    await tester.pumpWidget(host(isShown: false));
    await tester.pump(_exit ~/ 4);
    expect(focusNode.hasFocus, isFalse);
    focusNode.requestFocus();
    await tester.pump(_exit ~/ 4);
    expect(focusNode.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(presses, 0);
  });

  testWidgets('it lays out as its child', (tester) async {
    await tester.pumpWidget(_host(isShown: true));
    expect(
      tester.renderObject<RenderBox>(find.byType(MotionPresence)).size,
      const Size(40, 20),
    );
  });

  testWidgets('what is given a hidden offset rises into place as it fades '
      'in, and only paints there', (tester) async {
    Widget host({required bool isShown}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: MotionPresence(
          enter: _enter,
          exit: _exit,
          hiddenScale: 1,
          hiddenOffset: const Offset(0, 8),
          child: isShown
              ? const SizedBox(key: _childKey, width: 40, height: 20)
              : null,
        ),
      ),
    );
    // The outermost transform: the scale is inside it.
    double shift() => tester
        .widget<Transform>(
          find
              .ancestor(
                of: find.byKey(_childKey),
                matching: find.descendant(
                  of: find.byType(MotionPresence),
                  matching: find.byType(Transform),
                ),
              )
              .last,
        )
        .transform
        .getTranslation()
        .y;
    await tester.pumpWidget(host(isShown: false));

    await tester.pumpWidget(host(isShown: true));
    expect(shift(), 8);
    expect(_opacity(tester), 0);
    await tester.pump(_enter ~/ 4);
    final opacity = _opacity(tester);
    expect(opacity, inExclusiveRange(0.3, 1));
    expect(shift(), closeTo(8 * (1 - opacity), 1e-9));
    expect(shift(), greaterThan(1));
    expect(_scale(tester), 1);
    expect(tester.getTopLeft(find.byType(MotionPresence)), Offset.zero);

    await tester.pump(_enter);
    expect(shift(), 0);
    expect(_rests(tester), isTrue);
  });

  testWidgets('a transition of its own is told how far the child has come, '
      'and the child is still out of reach while it leaves', (tester) async {
    final told = <double>[];
    var taps = 0;
    Widget host({required bool isShown}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: MotionPresence(
          enter: _enter,
          exit: _exit,
          transitionBuilder: (shown, child) {
            told.add(shown.value);
            return Opacity(opacity: shown.value, child: child);
          },
          child: isShown
              ? GestureDetector(
                  key: _childKey,
                  onTap: () => taps++,
                  child: const SizedBox(width: 40, height: 20),
                )
              : null,
        ),
      ),
    );
    await tester.pumpWidget(host(isShown: true));
    expect(told.single, 1);
    expect(find.byType(ScaleTransition), findsNothing);

    await tester.pumpWidget(host(isShown: false));
    await tester.pump(_exit ~/ 2);
    await tester.tap(find.byKey(_childKey), warnIfMissed: false);
    expect(taps, 0);
    expect(find.byKey(_childKey), findsOneWidget);
    await tester.pump(_exit);
    expect(find.byKey(_childKey), findsNothing);
  });

  testWidgets('a transition of its own replaces the hidden scale and offset '
      'instead of adding to them', (tester) async {
    Widget host({required bool isShown}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: MotionPresence(
          enter: _enter,
          exit: _exit,
          hiddenScale: 0.5,
          hiddenOffset: const Offset(0, 8),
          transitionBuilder: (shown, child) =>
              FadeTransition(opacity: shown, child: child),
          child: isShown
              ? const SizedBox(key: _childKey, width: 40, height: 20)
              : null,
        ),
      ),
    );
    await tester.pumpWidget(host(isShown: false));
    await tester.pumpWidget(host(isShown: true));
    await tester.pump(_enter ~/ 4);

    expect(
      find.descendant(
        of: find.byType(MotionPresence),
        matching: find.byWidgetPredicate(
          (widget) => widget is Transform || widget is ScaleTransition,
        ),
      ),
      findsNothing,
    );
    expect(tester.getTopLeft(find.byKey(_childKey)), Offset.zero);
  });

  testWidgets('what is made to appear comes in through a transition of its '
      'own and from a hidden offset', (tester) async {
    final told = <double>[];
    Widget host({required bool viaTransition}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: MotionPresence(
          key: ValueKey(viaTransition),
          enter: _enter,
          exit: _exit,
          hiddenScale: 1,
          hiddenOffset: const Offset(0, 8),
          appears: true,
          transitionBuilder: viaTransition
              ? (shown, child) {
                  told.add(shown.value);
                  return FadeTransition(opacity: shown, child: child);
                }
              : null,
          child: const SizedBox(key: _childKey, width: 40, height: 20),
        ),
      ),
    );

    await tester.pumpWidget(host(viaTransition: true));
    expect(told.single, 0);
    await tester.pump(_enter ~/ 2);
    expect(_opacity(tester), inExclusiveRange(0, 1));
    await tester.pump(_enter ~/ 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(told.last, 1);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpWidget(host(viaTransition: false));
    expect(tester.getTopLeft(find.byKey(_childKey)).dy, 8);
    expect(_opacity(tester), 0);
    await tester.pump(_enter ~/ 2);
    expect(tester.getTopLeft(find.byKey(_childKey)).dy, inExclusiveRange(0, 8));
    await tester.pump(_enter ~/ 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(tester.getTopLeft(find.byKey(_childKey)).dy, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
