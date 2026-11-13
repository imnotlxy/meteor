import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_animated_size.dart';

import '../support/animation_controller_watch.dart';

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

  testWidgets('ends at once when motion is reduced while it grows', (
    tester,
  ) async {
    final controllers = AnimationControllerWatch();
    addTearDown(controllers.dispose);
    await tester.pumpWidget(_host(10, reducedMotion: false));
    await tester.pumpWidget(_host(50, reducedMotion: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_height(tester), inExclusiveRange(10, 50));

    await tester.pumpWidget(_host(50, reducedMotion: true));

    expect(tester.takeException(), isNull);
    expect(_height(tester), 50);
    expect(controllers.undisposed, isEmpty);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('holds an animation only while its size changes', (tester) async {
    final controllers = AnimationControllerWatch();
    addTearDown(controllers.dispose);
    await tester.pumpWidget(_host(10, reducedMotion: false));
    await tester.pumpWidget(_host(10, reducedMotion: false));
    expect(controllers.created, isEmpty);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpWidget(_host(50, reducedMotion: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(controllers.undisposed, hasLength(1));

    await tester.pump(const Duration(milliseconds: 101));
    expect(_height(tester), 50);
    expect(controllers.undisposed, isEmpty);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a change on the way goes on from the size it reached', (
    tester,
  ) async {
    await tester.pumpWidget(_host(10, reducedMotion: false));
    await tester.pumpWidget(_host(50, reducedMotion: false));
    await tester.pump(const Duration(milliseconds: 100));
    final reached = _height(tester);

    await tester.pumpWidget(_host(20, reducedMotion: false));
    expect(_height(tester), reached);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_height(tester), inExclusiveRange(20, reached));

    await tester.pumpAndSettle();
    expect(_height(tester), 20);
  });

  testWidgets('clips its child while it is smaller', (tester) async {
    await tester.pumpWidget(_host(10, reducedMotion: false));
    await tester.pumpWidget(_host(50, reducedMotion: false));
    await tester.pump(const Duration(milliseconds: 100));

    final box = tester.renderObject(find.byType(MotionAnimatedSize));
    expect(
      box,
      paints..clipRect(rect: Rect.fromLTWH(0, 0, 10, _height(tester))),
    );
    await tester.pumpAndSettle();
    expect(box, isNot(paints..clipRect()));
  });
}
