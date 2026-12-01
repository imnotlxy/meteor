import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/step_transition.dart';

import '../support/app_harness.dart';

/// A step as tall as [height], with a button that counts its presses.
class _Step extends StatefulWidget {
  const _Step(
    this.name, {
    super.key,
    required this.height,
    required this.onPressed,
  });

  final String name;
  final double height;
  final VoidCallback onPressed;

  @override
  State<_Step> createState() => _StepState();
}

class _StepState extends State<_Step> {
  /// Tells a step that kept its state from one that started afresh.
  final int birth = _births++;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: widget.height,
    child: Align(
      alignment: Alignment.topLeft,
      child: GestureDetector(
        onTap: widget.onPressed,
        child: SizedBox(width: 100, height: 40, child: Text(widget.name)),
      ),
    ),
  );
}

int _births = 0;

Widget _host(
  String step, {
  double height = 100,
  bool reducedMotion = false,
  void Function(String step)? onPressed,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 300,
        child: StepTransition(
          step: step,
          child: _Step(
            step,
            key: Key('step $step'),
            height: height,
            onPressed: () => onPressed?.call(step),
          ),
        ),
      ),
    ),
  ),
);

double _height(WidgetTester tester) =>
    tester.getSize(find.byType(StepTransition)).height;

double _opacityOf(WidgetTester tester, String step) => tester
    .widget<FadeTransition>(
      find
          .ancestor(of: find.text(step), matching: find.byType(FadeTransition))
          .first,
    )
    .opacity
    .value;

/// Whether no step moves: no animation of its own, and no frame asked for.
bool _rests(WidgetTester tester) =>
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

void main() {
  testWidgets('a step there from the start rests', (tester) async {
    await tester.pumpWidget(_host('waiting'));
    expect(_height(tester), 100);
    expect(_rests(tester), isTrue);
  });

  testWidgets('the step that ends fades out, then the next fades in while the '
      'height goes over to it', (tester) async {
    await tester.pumpWidget(_host('waiting'));
    await tester.pumpWidget(_host('compare', height: 200));

    expect(_opacityOf(tester, 'waiting'), 1);
    expect(_opacityOf(tester, 'compare'), 0);
    expect(_height(tester), 100);

    await tester.pump(const Duration(milliseconds: 50));
    expect(_opacityOf(tester, 'waiting'), inExclusiveRange(0.05, 0.95));
    expect(_opacityOf(tester, 'compare'), 0);
    expect(_height(tester), inExclusiveRange(100, 200));

    await tester.pump(const Duration(milliseconds: 50));
    expect(_opacityOf(tester, 'waiting'), 0);

    await tester.pump(const Duration(milliseconds: 50));
    expect(_opacityOf(tester, 'compare'), inExclusiveRange(0.05, 0.95));
    expect(_height(tester), inExclusiveRange(100, 200));

    await tester.pump(const Duration(milliseconds: 100));
    expect(_opacityOf(tester, 'compare'), 1);
    expect(_height(tester), 200);
    // An animation ends on the first frame past its duration.
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('waiting'), findsNothing);
    expect(_rests(tester), isTrue);
  });

  testWidgets('a step that takes less room hands it back over the change', (
    tester,
  ) async {
    await tester.pumpWidget(_host('compare', height: 200));
    await tester.pumpWidget(_host('done', height: 80));

    await tester.pump(const Duration(milliseconds: 125));
    expect(_height(tester), inExclusiveRange(80, 200));
    await tester.pump(const Duration(milliseconds: 125));
    expect(_height(tester), 80);
  });

  testWidgets('the step that ends takes no presses, and the next one only '
      'once it shows', (tester) async {
    final pressed = <String>[];
    await tester.pumpWidget(_host('waiting', onPressed: pressed.add));
    await tester.pumpWidget(
      _host('compare', height: 200, onPressed: pressed.add),
    );
    await tester.pump(const Duration(milliseconds: 20));

    await tester.tapAt(const Offset(20, 20));
    expect(pressed, isEmpty);

    await tester.pump(const Duration(milliseconds: 120));
    await tester.tapAt(const Offset(20, 20));
    expect(pressed, ['compare']);
  });

  testWidgets('the keyboard reaches neither the step that ends nor the next '
      'one before it shows', (tester) async {
    final pressed = <String>[];
    Widget host(String step) => testApp(
      home: Material(
        child: StepTransition(
          step: step,
          child: TextButton(
            onPressed: () => pressed.add(step),
            child: Text(step),
          ),
        ),
      ),
    );
    Future<void> tabAndEnter() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
    }

    await tester.pumpWidget(host('waiting'));
    await tester.pumpWidget(host('compare'));
    await tester.pump(const Duration(milliseconds: 20));
    await tabAndEnter();
    expect(pressed, isEmpty);

    await tester.pump(const Duration(milliseconds: 120));
    await tabAndEnter();
    expect(pressed, ['compare']);
  });

  testWidgets('the step that ends keeps its state while it fades', (
    tester,
  ) async {
    await tester.pumpWidget(_host('waiting'));
    final birth = tester.state<_StepState>(find.byType(_Step)).birth;

    await tester.pumpWidget(_host('compare'));
    await tester.pump(const Duration(milliseconds: 20));
    expect(
      tester.state<_StepState>(find.byKey(const Key('step waiting'))).birth,
      birth,
    );
    final arrived = tester
        .state<_StepState>(find.byKey(const Key('step compare')))
        .birth;

    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.state<_StepState>(find.byType(_Step)).birth, arrived);
  });

  testWidgets('a step that ends halfway in fades out from where it got to', (
    tester,
  ) async {
    await tester.pumpWidget(_host('waiting'));
    await tester.pumpWidget(_host('compare'));
    await tester.pump(const Duration(milliseconds: 150));
    final reached = _opacityOf(tester, 'compare');
    expect(reached, inExclusiveRange(0, 1));

    await tester.pumpWidget(_host('done'));
    expect(find.text('waiting'), findsNothing);
    expect(_opacityOf(tester, 'compare'), moreOrLessEquals(reached));
    await tester.pump(const Duration(milliseconds: 251));
    expect(find.text('compare'), findsNothing);
    expect(_opacityOf(tester, 'done'), 1);
  });

  testWidgets('under reduced motion the next step shows at once', (
    tester,
  ) async {
    await tester.pumpWidget(_host('waiting', reducedMotion: true));
    await tester.pumpWidget(_host('compare', height: 200, reducedMotion: true));

    expect(find.text('waiting'), findsNothing);
    expect(_opacityOf(tester, 'compare'), 1);
    expect(_height(tester), 200);
    expect(_rests(tester), isTrue);
  });

  testWidgets('reduced motion turned on midway ends the change', (
    tester,
  ) async {
    await tester.pumpWidget(_host('waiting'));
    await tester.pumpWidget(_host('compare', height: 200));
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(_host('compare', height: 200, reducedMotion: true));
    expect(find.text('waiting'), findsNothing);
    expect(_height(tester), 200);
    await tester.pump();
    expect(_rests(tester), isTrue);
  });
}
