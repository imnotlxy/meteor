import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/overflow_scroll_row.dart';

import '../support/app_harness.dart';

const _viewportWidth = 300.0;
const _itemWidth = 100.0;
const _itemCount = 10;
const _boundaryKey = ValueKey('boundary');

Widget _harness({
  double width = _viewportWidth,
  int itemCount = _itemCount,
  bool disableAnimations = false,
  TextDirection textDirection = TextDirection.ltr,
}) {
  return testApp(
    home: Directionality(
      textDirection: textDirection,
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: disableAnimations),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: RepaintBoundary(
                key: _boundaryKey,
                child: ColoredBox(
                  color: const Color(0xFFFFFFFF),
                  child: SizedBox(
                    width: width,
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      heightFactor: 1,
                      child: OverflowScrollRow(
                        child: Row(
                          children: [
                            for (var i = 0; i < itemCount; i++)
                              _Item(key: ValueKey(i)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// A black block that takes the focus, so that an edge fading it out shows
/// as the white behind it.
class _Item extends StatelessWidget {
  const _Item({super.key});

  @override
  Widget build(BuildContext context) {
    return Focus(
      child: const ColoredBox(
        color: Color(0xFF000000),
        child: SizedBox(width: _itemWidth, height: 40),
      ),
    );
  }
}

ScrollPosition _position(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable)).position;

Offset _center(WidgetTester tester) =>
    tester.getCenter(find.byType(OverflowScrollRow));

Future<TestGesture> _hover(WidgetTester tester) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: const Offset(700, 500));
  addTearDown(mouse.removePointer);
  await mouse.moveTo(_center(tester));
  await tester.pump();
  return mouse;
}

Future<void> _wheel(WidgetTester tester, Offset delta) async {
  final pointer = TestPointer(1, PointerDeviceKind.mouse)
    ..hover(_center(tester));
  await tester.sendEventToBinding(pointer.scroll(delta));
  await tester.pump();
}

/// Whether the row is faded out at [dx] from its left edge.
Future<bool> _isFadedAt(WidgetTester tester, double dx) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundaryKey),
  );
  final red = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final offset = (20 * image.width + dx.round()) * 4;
    image.dispose();
    return bytes!.getUint8(offset);
  });
  return red! > 128;
}

void main() {
  testWidgets('a row that fits has no fade, buttons or scrolling', (
    tester,
  ) async {
    await tester.pumpWidget(_harness(itemCount: 2));
    await tester.pump();
    await _hover(tester);

    expect(find.byType(ShaderMask), findsNothing);
    expect(find.byKey(const ValueKey('pageBack')), findsNothing);
    expect(find.byKey(const ValueKey('pageForward')), findsNothing);
    expect(
      tester.getSize(find.byType(OverflowScrollRow)),
      const Size(2 * _itemWidth, 40),
    );
    await _wheel(tester, const Offset(0, 50));
    expect(_position(tester).pixels, 0);
  });

  testWidgets('a vertical wheel moves the row sideways', (tester) async {
    await tester.pumpWidget(_harness());
    await tester.pump();

    await _wheel(tester, const Offset(0, 120));
    expect(_position(tester).pixels, 120);
    await _wheel(tester, const Offset(0, -50));
    expect(_position(tester).pixels, 70);
  });

  testWidgets('a mouse drags the row', (tester) async {
    await tester.pumpWidget(_harness());
    await tester.pump();

    await tester.drag(
      find.byType(OverflowScrollRow),
      const Offset(-150, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, greaterThan(100));
  });

  testWidgets('only an edge with more behind it fades', (tester) async {
    await tester.pumpWidget(_harness());
    await tester.pump();
    expect(await _isFadedAt(tester, 1), isFalse);
    expect(await _isFadedAt(tester, _viewportWidth - 2), isTrue);
    expect(await _isFadedAt(tester, _viewportWidth / 2), isFalse);

    _position(tester).jumpTo(200);
    await tester.pump();
    await tester.pump();
    expect(await _isFadedAt(tester, 1), isTrue);
    expect(await _isFadedAt(tester, _viewportWidth - 2), isTrue);

    _position(tester).jumpTo(_position(tester).maxScrollExtent);
    await tester.pump();
    await tester.pump();
    expect(await _isFadedAt(tester, 1), isTrue);
    expect(await _isFadedAt(tester, _viewportWidth - 2), isFalse);
  });

  testWidgets('the fade follows the reading direction', (tester) async {
    await tester.pumpWidget(_harness(textDirection: TextDirection.rtl));
    await tester.pump();
    expect(await _isFadedAt(tester, 1), isTrue);
    expect(await _isFadedAt(tester, _viewportWidth - 2), isFalse);
  });

  testWidgets('under a mouse, buttons page towards what is hidden', (
    tester,
  ) async {
    await tester.pumpWidget(_harness());
    await tester.pump();
    final back = find.byKey(const ValueKey('pageBack'));
    final forward = find.byKey(const ValueKey('pageForward'));
    expect(forward, findsNothing);

    await _hover(tester);
    expect(back, findsNothing);
    expect(forward, findsOneWidget);
    expect(tester.getCenter(forward).dx, greaterThan(_viewportWidth - 40));

    await tester.tap(forward);
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, _viewportWidth * 0.8);
    expect(back, findsOneWidget);
    expect(tester.getCenter(back).dx, lessThan(40));

    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, 0);
    expect(back, findsNothing);

    _position(tester).jumpTo(_position(tester).maxScrollExtent);
    await tester.pump();
    await tester.pump();
    expect(forward, findsNothing);
  });

  testWidgets('the buttons leave with the mouse', (tester) async {
    await tester.pumpWidget(_harness());
    await tester.pump();
    final mouse = await _hover(tester);
    expect(find.byKey(const ValueKey('pageForward')), findsOneWidget);

    await mouse.moveTo(const Offset(700, 500));
    await tester.pump();
    expect(find.byKey(const ValueKey('pageForward')), findsNothing);
  });

  testWidgets('a touch gets no buttons', (tester) async {
    await tester.pumpWidget(_harness());
    await tester.pump();

    final touch = await tester.startGesture(_center(tester));
    await tester.pump();
    expect(find.byKey(const ValueKey('pageForward')), findsNothing);
    await touch.moveBy(const Offset(-120, 0));
    await tester.pump();
    expect(_position(tester).pixels, greaterThan(0));
    expect(find.byKey(const ValueKey('pageBack')), findsNothing);
    expect(find.byKey(const ValueKey('pageForward')), findsNothing);
    await touch.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pageBack')), findsNothing);
    expect(find.byKey(const ValueKey('pageForward')), findsNothing);
  });

  testWidgets('paging jumps when motion is reduced', (tester) async {
    await tester.pumpWidget(_harness(disableAnimations: true));
    await tester.pump();
    await _hover(tester);

    await tester.tap(find.byKey(const ValueKey('pageForward')));
    expect(_position(tester).pixels, _viewportWidth * 0.8);
  });

  testWidgets('the keyboard focus comes into view, clear of the edges', (
    tester,
  ) async {
    await tester.pumpWidget(_harness());
    await tester.pump();

    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
    }
    final focused = tester.getRect(find.byKey(const ValueKey(4)));
    expect(focused.left, greaterThanOrEqualTo(40));
    expect(focused.right, lessThanOrEqualTo(_viewportWidth - 40));

    for (var i = 0; i < 3; i++) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
    }
    final earlier = tester.getRect(find.byKey(const ValueKey(1)));
    expect(earlier.left, greaterThanOrEqualTo(40));
    expect(earlier.right, lessThanOrEqualTo(_viewportWidth - 40));
  });
}
