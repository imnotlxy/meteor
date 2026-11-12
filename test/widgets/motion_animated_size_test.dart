import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_animated_size.dart';

Widget _host(double height, {required bool reducedMotion}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reducedMotion),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Align(
      alignment: Alignment.topLeft,
      child: Builder(
        builder: (context) => MotionAnimatedSize(
          duration: Motion.of(context).short4,
          child: SizedBox(key: const Key('box'), width: 10, height: height),
        ),
      ),
    ),
  ),
);

double _height(WidgetTester tester) =>
    tester.getSize(find.byType(MotionAnimatedSize)).height;

void main() {
  testWidgets('grows over its step', (tester) async {
    await tester.pumpWidget(_host(10, reducedMotion: false));
    await tester.pumpWidget(_host(50, reducedMotion: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_height(tester), inExclusiveRange(10, 50));

    await tester.pumpAndSettle();
    expect(_height(tester), 50);
  });

  testWidgets('takes the new size at once under reduced motion', (
    tester,
  ) async {
    await tester.pumpWidget(_host(10, reducedMotion: true));
    await tester.pumpWidget(_host(50, reducedMotion: true));

    expect(tester.takeException(), isNull);
    expect(_height(tester), 50);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
