import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/min_tap_target.dart';

void main() {
  late int presses;
  final button = find.byKey(const ValueKey('button'));

  setUp(() => presses = 0);

  Widget buildTarget({
    AlignmentGeometry alignment = Alignment.center,
    Size minSize = const Size.square(kMinInteractiveDimension),
  }) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: MinTapTarget(
          alignment: alignment,
          minSize: minSize,
          child: GestureDetector(
            key: const ValueKey('button'),
            onTap: () => presses++,
            child: const ColoredBox(
              color: Color(0xFF000000),
              child: SizedBox(width: 20, height: 10),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('takes up the minimum size and keeps its child as it is', (
    tester,
  ) async {
    await tester.pumpWidget(buildTarget());

    expect(tester.getSize(find.byType(MinTapTarget)), const Size(48, 48));
    expect(tester.getSize(button), const Size(20, 10));
    expect(
      tester.getCenter(button),
      tester.getCenter(find.byType(MinTapTarget)),
    );
  });

  testWidgets('hands presses around the child to it', (tester) async {
    await tester.pumpWidget(buildTarget());
    final area = tester.getRect(find.byType(MinTapTarget)).deflate(1);

    for (final corner in [area.topLeft, area.bottomRight]) {
      await tester.tapAt(corner);
    }

    expect(presses, 2);
  });

  testWidgets('leaves presses outside its area alone', (tester) async {
    await tester.pumpWidget(buildTarget());
    final area = tester.getRect(find.byType(MinTapTarget));

    await tester.tapAt(area.topLeft - const Offset(1, 1));

    expect(presses, 0);
  });

  testWidgets('places the child by its alignment', (tester) async {
    await tester.pumpWidget(
      buildTarget(alignment: AlignmentDirectional.centerEnd),
    );

    expect(
      tester.getRect(button).right,
      tester.getRect(find.byType(MinTapTarget)).right,
    );
  });

  testWidgets('does not grow without a minimum size', (tester) async {
    await tester.pumpWidget(buildTarget(minSize: Size.zero));

    expect(tester.getSize(find.byType(MinTapTarget)), const Size(20, 10));
  });

  testWidgets('counts towards the intrinsic size of what surrounds it', (
    tester,
  ) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: IntrinsicHeight(child: buildTarget())),
      ),
    );

    expect(tester.getSize(find.byType(IntrinsicHeight)).height, 48);
  });
}
