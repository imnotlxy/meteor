import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/typing_dots.dart';

Widget _host({required bool reducedMotion}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: const Center(child: TypingDots(color: Color(0xFF000000))),
);

final _restingY = TypingDots.size.height / 2;
const _topY = TypingDots.dotDiameter / 2;

Finder get _dots => find.descendant(
  of: find.byType(TypingDots),
  matching: find.byType(CustomPaint),
);

PaintPattern _paintsDotsAt(List<double> heights) {
  var pattern = paints;
  for (final y in heights) {
    pattern = pattern..circle(y: y);
  }
  return pattern;
}

void main() {
  testWidgets('the first dot is at the top a quarter into each loop', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reducedMotion: false));
    // The loop starts counting on the first frame after it was made.
    await tester.pump();
    expect(_dots, _paintsDotsAt([_restingY, _restingY, _restingY]));

    await tester.pump(Motion.typingLoop ~/ 4);
    expect(_dots, paints..circle(y: _topY));

    await tester.pump(Motion.typingLoop * 0.75);
    expect(_dots, paints..circle(y: _restingY));
    await tester.pump(Motion.typingLoop ~/ 4);
    expect(_dots, paints..circle(y: _topY));
    expect(tester.binding.transientCallbackCount, 1);
  });

  testWidgets('holds still without a ticker under reduced motion', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reducedMotion: true));

    expect(_dots, _paintsDotsAt([_restingY, _restingY, _restingY]));
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('follows reduced motion turning on and off', (tester) async {
    await tester.pumpWidget(_host(reducedMotion: false));
    await tester.pump();
    await tester.pump(Motion.typingLoop ~/ 4);
    expect(_dots, paints..circle(y: _topY));

    await tester.pumpWidget(_host(reducedMotion: true));
    expect(_dots, _paintsDotsAt([_restingY, _restingY, _restingY]));
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pump(Motion.typingLoop ~/ 4);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpWidget(_host(reducedMotion: false));
    expect(tester.binding.transientCallbackCount, 1);
    await tester.pump(Motion.typingLoop ~/ 2);
    expect(_dots, isNot(_paintsDotsAt([_restingY, _restingY, _restingY])));
  });
}
