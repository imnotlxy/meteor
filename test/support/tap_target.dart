import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/min_tap_target.dart';

/// Expects the touch area around [control] to be at least 48 by 48, by
/// pressing its corners: [pressCount] has to go up for each of them. A screen
/// reader has to find one labelled button of that same area, and pressing it
/// has to count as well.
Future<void> expectMinTapTarget(
  WidgetTester tester,
  Finder control, {
  required int Function() pressCount,
}) async {
  final target = find.ancestor(
    of: control,
    matching: find.byType(MinTapTarget),
  );
  final area = tester.getRect(target.first);
  expect(area.width, greaterThanOrEqualTo(kMinInteractiveDimension));
  expect(area.height, greaterThanOrEqualTo(kMinInteractiveDimension));

  await _expectOneSemanticsButton(tester, target.first, pressCount);

  final inner = area.deflate(1);
  for (final corner in [
    inner.topLeft,
    inner.topRight,
    inner.bottomLeft,
    inner.bottomRight,
  ]) {
    final before = pressCount();
    await tester.tapAt(corner, kind: PointerDeviceKind.touch);
    await tester.pump(const Duration(milliseconds: 500));
    expect(pressCount(), before + 1, reason: 'a press at $corner');
  }
}

Future<void> _expectOneSemanticsButton(
  WidgetTester tester,
  Finder target,
  int Function() pressCount,
) async {
  final handle = tester.ensureSemantics();
  await tester.pump();
  final node = tester.getSemantics(target);
  final data = node.getSemanticsData();

  expect(node.rect.size, tester.getSize(target));
  expect(data.flagsCollection.isButton, isTrue);
  expect('${data.label}${data.tooltip}', isNotEmpty);
  expect(data.hasAction(SemanticsAction.tap), isTrue);

  var actionableDescendants = 0;
  void count(SemanticsNode descendant) {
    if (!descendant.isMergedIntoParent &&
        descendant.getSemanticsData().hasAction(SemanticsAction.tap)) {
      actionableDescendants++;
    }
    descendant.visitChildren((child) {
      count(child);
      return true;
    });
  }

  node.visitChildren((child) {
    count(child);
    return true;
  });
  expect(actionableDescendants, 0);

  final before = pressCount();
  node.owner!.performAction(node.id, SemanticsAction.tap);
  await tester.pump(const Duration(milliseconds: 500));
  expect(pressCount(), before + 1, reason: 'a press through the screen reader');
  handle.dispose();
}
