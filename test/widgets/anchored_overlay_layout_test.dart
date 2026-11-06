import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/anchored_overlay_layout.dart';

const _anchorKey = ValueKey('anchor');
const _menuKey = ValueKey('menu');
const _overlayKey = ValueKey('overlay');

class _FollowAnchorDelegate extends AnchoredOverlayDelegate {
  const _FollowAnchorDelegate(MenuAnchorTracker anchor) : super(anchor: anchor);

  @override
  BoxConstraints constraintsForChild(
    int index,
    Size size,
    List<Size> previousSizes,
  ) => BoxConstraints.loose(size);

  @override
  List<Offset> positionChildren(Size size, List<Size> childSizes) => [
    anchor!.rect.topLeft,
  ];

  @override
  bool shouldRelayout(_FollowAnchorDelegate oldDelegate) => false;
}

Widget _anchorAt(
  Offset position, {
  Widget child = const SizedBox.square(dimension: 20),
}) {
  return Positioned(
    key: _anchorKey,
    left: position.dx,
    top: position.dy,
    child: Builder(builder: (context) => child),
  );
}

Widget _overlayFollowing(MenuAnchorTracker tracker) {
  return Positioned.fill(
    key: _overlayKey,
    child: AnchoredOverlayLayout(
      delegate: _FollowAnchorDelegate(tracker),
      children: const [SizedBox.square(key: _menuKey, dimension: 10)],
    ),
  );
}

Future<void> _pumpStack(WidgetTester tester, List<Widget> children) {
  return tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(children: children),
    ),
  );
}

Future<MenuAnchorTracker> _trackAnchor(
  WidgetTester tester,
  Widget anchor,
) async {
  await _pumpStack(tester, [anchor]);
  final tracker = MenuAnchorTracker.maybeOf(
    tester.element(find.byType(Builder)),
  );
  return tracker!;
}

void main() {
  testWidgets('keeps the last rect when painted while the anchor is '
      'deactivated but not yet unmounted', (tester) async {
    final anchor = _anchorAt(const Offset(40, 30));
    final tracker = await _trackAnchor(tester, anchor);
    await _pumpStack(tester, [anchor, _overlayFollowing(tracker)]);

    await _pumpStack(tester, [_overlayFollowing(tracker)]);

    expect(tester.getTopLeft(find.byKey(_menuKey)), const Offset(40, 30));
  });

  testWidgets('follows the anchor while it moves', (tester) async {
    final tracker = await _trackAnchor(tester, _anchorAt(const Offset(40, 30)));
    await _pumpStack(tester, [
      _anchorAt(const Offset(40, 30)),
      _overlayFollowing(tracker),
    ]);

    await _pumpStack(tester, [
      _anchorAt(const Offset(70, 90)),
      _overlayFollowing(tracker),
    ]);
    await tester.pump();

    expect(tester.getTopLeft(find.byKey(_menuKey)), const Offset(70, 90));
  });

  testWidgets('follows a new render box under the same anchor element', (
    tester,
  ) async {
    final tracker = await _trackAnchor(tester, _anchorAt(const Offset(40, 30)));
    await _pumpStack(tester, [
      _anchorAt(const Offset(40, 30)),
      _overlayFollowing(tracker),
    ]);

    await _pumpStack(tester, [
      _anchorAt(
        const Offset(40, 30),
        child: const Padding(
          padding: EdgeInsets.zero,
          child: SizedBox.square(dimension: 60),
        ),
      ),
      _overlayFollowing(tracker),
    ]);
    await tester.pump();

    expect(tracker.rect.size, const Size.square(60));
  });
}
