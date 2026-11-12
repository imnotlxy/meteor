import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/animated_ellipsis.dart';

Widget _host({required bool reducedMotion}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: const Directionality(
    textDirection: TextDirection.ltr,
    child: DefaultTextStyle(
      style: TextStyle(color: Color(0xFF000000)),
      child: AnimatedEllipsis(),
    ),
  ),
);

int _shownDots(WidgetTester tester) {
  final text = tester.widget<RichText>(find.byType(RichText)).text;
  var count = 0;
  text.visitChildren((span) {
    if (span is TextSpan && span.text == '.' && span.style!.color!.a > 0) {
      count++;
    }
    return true;
  });
  return count;
}

void main() {
  testWidgets('shows one dot more each quarter of the loop', (tester) async {
    await tester.pumpWidget(_host(reducedMotion: false));
    // The loop starts counting on the first frame after it was made.
    await tester.pump();
    expect(_shownDots(tester), 0);

    final quarter = Motion.ellipsisLoop ~/ 4;
    for (final dots in [1, 2, 3, 0]) {
      await tester.pump(quarter);
      expect(_shownDots(tester), dots);
    }
    expect(tester.binding.transientCallbackCount, 1);
  });

  testWidgets('holds still without a ticker under reduced motion', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reducedMotion: true));

    expect(find.text('…'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('follows reduced motion turning on and off', (tester) async {
    await tester.pumpWidget(_host(reducedMotion: false));
    await tester.pumpWidget(_host(reducedMotion: true));
    expect(find.text('…'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);

    await tester.pumpWidget(_host(reducedMotion: false));
    expect(find.text('…'), findsNothing);
    expect(tester.binding.transientCallbackCount, 1);
  });
}
