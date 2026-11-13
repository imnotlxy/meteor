import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_switcher.dart';

import '../support/animation_controller_watch.dart';

const _step = Durations.short3;

Widget _host(
  Widget child, {
  bool reducedMotion = false,
  double hiddenScale = 0.7,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Center(
      child: Builder(
        builder: (context) => MotionSwitcher(
          duration: Motion.of(context).short3,
          hiddenScale: hiddenScale,
          child: child,
        ),
      ),
    ),
  ),
);

Widget _box(String name) => SizedBox(
  key: ValueKey(name),
  width: 40,
  height: 40,
  child: Text(name, semanticsLabel: 'box $name'),
);

Finder _transitionOf<T extends Widget>(String name) => find
    .ancestor(of: find.byKey(ValueKey(name)), matching: find.byType(T))
    .first;

double _opacity(WidgetTester tester, String name) => tester
    .widget<FadeTransition>(_transitionOf<FadeTransition>(name))
    .opacity
    .value;

double _scale(WidgetTester tester, String name) => tester
    .widget<ScaleTransition>(_transitionOf<ScaleTransition>(name))
    .scale
    .value;

bool _rests(WidgetTester tester, String name) =>
    identical(
      tester
          .widget<FadeTransition>(_transitionOf<FadeTransition>(name))
          .opacity,
      kAlwaysCompleteAnimation,
    ) &&
    identical(
      tester
          .widget<ScaleTransition>(_transitionOf<ScaleTransition>(name))
          .scale,
      kAlwaysCompleteAnimation,
    );

void main() {
  testWidgets('what is there from the start rests, with no animation', (
    tester,
  ) async {
    final controllers = AnimationControllerWatch();
    addTearDown(controllers.dispose);
    await tester.pumpWidget(_host(_box('a')));

    expect(_rests(tester, 'a'), isTrue);
    expect(controllers.created, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a child updated in place keeps its state and does not move', (
    tester,
  ) async {
    await tester.pumpWidget(_host(const _Counter(key: ValueKey('a'))));
    await tester.tap(find.byType(_Counter));
    await tester.pump();
    expect(find.text('1'), findsOneWidget);

    await tester.pumpWidget(_host(const _Counter(key: ValueKey('a'))));

    expect(find.text('1'), findsOneWidget);
    expect(_rests(tester, 'a'), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('the next child grows and fades in as the last one shrinks and '
      'fades out, and both let go of their animations after', (tester) async {
    final controllers = AnimationControllerWatch();
    addTearDown(controllers.dispose);
    await tester.pumpWidget(_host(_box('a')));

    await tester.pumpWidget(_host(_box('b')));
    expect(_opacity(tester, 'b'), 0);
    expect(_scale(tester, 'b'), 0.7);
    expect(_opacity(tester, 'a'), 1);
    expect(_scale(tester, 'a'), 1);

    await tester.pump(_step ~/ 4);
    final entering = _opacity(tester, 'b');
    final leaving = _opacity(tester, 'a');
    expect(entering, inExclusiveRange(0, 1));
    expect(leaving, inExclusiveRange(0, 1));
    expect(_scale(tester, 'b'), closeTo(0.7 + 0.3 * entering, 1e-9));
    expect(_scale(tester, 'a'), closeTo(0.7 + 0.3 * leaving, 1e-9));
    // Both are still well visible while they are far from their full size,
    // so the change in size is there to be seen.
    expect(entering, greaterThan(0.3));
    expect(leaving, greaterThan(0.3));
    expect(_scale(tester, 'b'), lessThan(0.95));
    expect(_scale(tester, 'a'), lessThan(0.95));

    await tester.pump(_step ~/ 4);
    expect(_opacity(tester, 'b'), greaterThan(entering));
    expect(_opacity(tester, 'a'), lessThan(leaving));

    await tester.pump(_step ~/ 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.byKey(const ValueKey('a')), findsNothing);
    expect(_rests(tester, 'b'), isTrue);
    expect(controllers.created, hasLength(2));
    expect(controllers.undisposed, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('without a hidden scale only the opacity moves', (tester) async {
    await tester.pumpWidget(_host(_box('a'), hiddenScale: 1));
    await tester.pumpWidget(_host(_box('b'), hiddenScale: 1));
    await tester.pump(_step ~/ 2);

    expect(_opacity(tester, 'b'), inExclusiveRange(0, 1));
    expect(_scale(tester, 'b'), 1);
    expect(_scale(tester, 'a'), 1);
  });

  testWidgets('what leaves is out of reach, but a press it had goes on', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final downs = <String>[];
    final ups = <String>[];
    // The one that leaves is larger, so a press beside the next one would
    // land on it if it were still in reach.
    Widget box(String name) => Listener(
      key: ValueKey(name),
      onPointerDown: (_) => downs.add(name),
      onPointerUp: (_) => ups.add(name),
      child: SizedBox.square(
        dimension: name == 'a' ? 80 : 40,
        child: Text(name, semanticsLabel: 'box $name'),
      ),
    );
    await tester.pumpWidget(_host(box('a')));
    final press = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('a'))),
      kind: PointerDeviceKind.touch,
    );

    await tester.pumpWidget(_host(box('b')));
    await tester.pump(_step ~/ 2);
    await press.up();
    expect(downs, ['a']);
    expect(ups, ['a'], reason: 'the press that began on it ends on it');
    expect(find.semantics.byLabel('box a'), findsNothing);

    await tester.tapAt(
      tester.getTopLeft(find.byKey(const ValueKey('a'))) + const Offset(4, 4),
    );
    expect(downs, ['a'], reason: 'nothing takes a press beside the next one');
    await tester.tapAt(tester.getCenter(find.byKey(const ValueKey('b'))));
    expect(downs, ['a', 'b']);
    semantics.dispose();
  });

  testWidgets('a child that comes back while it leaves turns around where '
      'it is, as the one it was', (tester) async {
    await tester.pumpWidget(_host(const _Counter(key: ValueKey('a'))));
    await tester.tap(find.byType(_Counter));
    await tester.pump();
    await tester.pumpWidget(_host(_box('b')));
    await tester.pump(_step ~/ 4);
    final leftOfA = _opacity(tester, 'a');
    final shownOfB = _opacity(tester, 'b');

    await tester.pumpWidget(_host(const _Counter(key: ValueKey('a'))));
    expect(find.byKey(const ValueKey('a')), findsOneWidget);
    expect(find.text('1'), findsOneWidget, reason: 'it keeps its state');
    expect(_opacity(tester, 'a'), closeTo(leftOfA, 1e-9));
    expect(_opacity(tester, 'b'), closeTo(shownOfB, 1e-9));

    await tester.pump(_step ~/ 4);
    expect(_opacity(tester, 'a'), greaterThan(leftOfA));
    expect(_opacity(tester, 'b'), lessThan(shownOfB));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('b')), findsNothing);
    expect(find.text('1'), findsOneWidget);
    expect(_rests(tester, 'a'), isTrue);
  });

  testWidgets('under reduced motion the next child is there at once', (
    tester,
  ) async {
    final controllers = AnimationControllerWatch();
    addTearDown(controllers.dispose);
    await tester.pumpWidget(_host(_box('a'), reducedMotion: true));

    await tester.pumpWidget(_host(_box('b'), reducedMotion: true));

    expect(find.byKey(const ValueKey('a')), findsNothing);
    expect(_rests(tester, 'b'), isTrue);
    expect(controllers.created, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('reducing motion halfway ends the change at once', (
    tester,
  ) async {
    await tester.pumpWidget(_host(_box('a')));
    await tester.pumpWidget(_host(_box('b')));
    await tester.pump(_step ~/ 2);

    await tester.pumpWidget(_host(_box('b'), reducedMotion: true));

    expect(find.byKey(const ValueKey('a')), findsNothing);
    expect(_rests(tester, 'b'), isTrue);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a text field that stays keeps its focus and its composing '
      'text through a change beside it', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    Widget field(String trailing) => MaterialApp(
      home: Material(
        child: Row(
          children: [
            Expanded(
              child: MotionSwitcher(
                duration: Durations.short3,
                child: TextField(
                  key: const ValueKey('text'),
                  controller: controller,
                  focusNode: focusNode,
                ),
              ),
            ),
            MotionSwitcher(
              duration: Durations.short3,
              hiddenScale: 0.7,
              child: Icon(
                trailing == 'send' ? Icons.send : Icons.mic,
                key: ValueKey(trailing),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpWidget(field('mic'));
    await tester.showKeyboard(find.byType(TextField));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pumpWidget(field('send'));
    await tester.pump(_step ~/ 2);

    expect(focusNode.hasFocus, isTrue);
    expect(controller.value.composing, const TextRange(start: 0, end: 2));
    await tester.pumpAndSettle();
    expect(focusNode.hasFocus, isTrue);
    expect(controller.value.composing, const TextRange(start: 0, end: 2));
    expect(controller.text, 'ni');
  });
}

class _Counter extends StatefulWidget {
  const _Counter({super.key});

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int _count = 0;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: () => setState(() => _count++),
    child: SizedBox(width: 40, height: 40, child: Text('$_count')),
  );
}
