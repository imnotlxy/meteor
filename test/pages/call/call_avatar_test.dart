import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/call/call_widgets.dart';
import 'package:meteor/theme/motion.dart';

import '../../support/app_harness.dart';

Widget _host({required bool reducedMotion, bool pulsing = true}) => testApp(
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reducedMotion),
      child: Center(
        child: CallAvatar(name: 'Alice', radius: 40, pulsing: pulsing),
      ),
    ),
  ),
);

Animation<double> _ringProgress(WidgetTester tester) {
  final painter = tester
      .widgetList<CustomPaint>(
        find.ancestor(
          of: find.byType(AnimatedContainer),
          matching: find.byType(CustomPaint),
        ),
      )
      .map((paint) => paint.painter)
      .whereType<CustomPainter>()
      .single;
  return (painter as dynamic).progress as Animation<double>;
}

void main() {
  testWidgets('rings spread out once per loop while it rings', (tester) async {
    await tester.pumpWidget(_host(reducedMotion: false));

    await tester.pump(Motion.ringingLoop ~/ 4);
    expect(_ringProgress(tester).value, closeTo(0.25, 0.01));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
  });

  testWidgets('shows a still ring without a ticker under reduced motion', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reducedMotion: true));
    await tester.pumpAndSettle();

    expect(_ringProgress(tester).value, 0);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('stops when reduced motion turns on, starts when it turns off', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reducedMotion: false));
    await tester.pump(Motion.ringingLoop ~/ 4);

    await tester.pumpWidget(_host(reducedMotion: true));
    await tester.pumpAndSettle();
    expect(_ringProgress(tester).value, 0);
    expect(tester.binding.transientCallbackCount, 0);

    await tester.pumpWidget(_host(reducedMotion: false));
    await tester.pump(Motion.ringingLoop ~/ 4);
    expect(_ringProgress(tester).value, greaterThan(0));
  });

  testWidgets('has no ticker when it does not ring', (tester) async {
    await tester.pumpWidget(_host(reducedMotion: false, pulsing: false));
    await tester.pumpAndSettle();

    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
