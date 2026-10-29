import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';

const _actions = [
  AnchoredMenuAction(value: 'reply', icon: Icons.reply, label: 'Reply'),
  AnchoredMenuAction(value: 'copy', icon: Icons.copy, label: 'Copy'),
  AnchoredMenuAction(
    value: 'delete',
    icon: Icons.delete,
    label: 'Delete',
    destructive: true,
  ),
];

const _moreActions = [
  AnchoredMenuAction(value: 'pin', icon: Icons.push_pin, label: 'Pin'),
  AnchoredMenuAction(value: 'report', icon: Icons.flag, label: 'Report'),
];

void main() {
  group('AnchoredContextMenuLayout.compute', () {
    const bounds = Rect.fromLTWH(8, 8, 404, 844);
    const menu = Size(220, 300);
    const reactions = Size(264, 44);
    const gap = AnchoredContextMenuLayout.gap;

    void expectInside(Rect rect) {
      expect(rect.left, greaterThanOrEqualTo(bounds.left));
      expect(rect.top, greaterThanOrEqualTo(bounds.top));
      expect(rect.right, lessThanOrEqualTo(bounds.right));
      expect(rect.bottom, lessThanOrEqualTo(bounds.bottom));
    }

    ({Rect reactions, Rect menu}) place(
      Rect anchor, {
      bool alignEnd = false,
      bool followPointer = false,
      Size menuSize = menu,
    }) {
      final layout = AnchoredContextMenuLayout.compute(
        bounds: bounds,
        anchor: anchor,
        menuSize: menuSize,
        reactionSize: reactions,
        alignEnd: alignEnd,
        followPointer: followPointer,
      );
      return (
        reactions: layout.reactionOffset! & reactions,
        menu: layout.menuOffset & menuSize,
      );
    }

    test('splits the pill above and the menu below a mid-screen bubble', () {
      const anchor = Rect.fromLTWH(48, 300, 280, 60);
      final placed = place(anchor);

      expect(placed.reactions.bottom, anchor.top - gap);
      expect(placed.menu.top, anchor.bottom + gap);
      expect(placed.menu.left, anchor.left);
      expect(placed.reactions.left, anchor.left);
    });

    test('aligns with the end of an own bubble', () {
      const anchor = Rect.fromLTWH(120, 300, 280, 60);
      final placed = place(anchor, alignEnd: true);

      expect(placed.menu.right, anchor.right);
      expect(placed.reactions.right, anchor.right);
    });

    test('puts both below a bubble at the top of the screen', () {
      const anchor = Rect.fromLTWH(48, 20, 280, 40);
      final placed = place(anchor);

      expect(placed.reactions.top, anchor.bottom + gap);
      expect(placed.menu.top, placed.reactions.bottom + gap);
      expectInside(placed.reactions);
      expectInside(placed.menu);
    });

    test('flips both above a bubble at the bottom of the screen', () {
      const anchor = Rect.fromLTWH(120, 700, 280, 60);
      final placed = place(anchor, alignEnd: true);

      expect(placed.menu.bottom, anchor.top - gap);
      expect(placed.reactions.bottom, placed.menu.top - gap);
      expectInside(placed.reactions);
      expectInside(placed.menu);
    });

    test('stays on-screen over a bubble taller than the screen', () {
      const anchor = Rect.fromLTWH(48, -200, 280, 1400);
      final placed = place(anchor);

      expectInside(placed.reactions);
      expectInside(placed.menu);
      expect(placed.menu.top, placed.reactions.bottom + gap);
    });

    test('opens at the pointer and flips left and up near the corner', () {
      final atPointer = place(
        const Rect.fromLTWH(100, 300, 0, 0),
        followPointer: true,
      );
      expect(atPointer.menu.topLeft, const Offset(100, 300 + gap));
      expect(atPointer.reactions.bottom, 300 - gap);

      final nearCorner = place(
        const Rect.fromLTWH(400, 840, 0, 0),
        followPointer: true,
      );
      expect(nearCorner.menu.right, lessThanOrEqualTo(400));
      expect(nearCorner.menu.bottom, 840 - gap);
      expectInside(nearCorner.reactions);
      expectInside(nearCorner.menu);
    });

    test('clamps a pill wider than the space beside the anchor', () {
      final placed = place(
        const Rect.fromLTWH(380, 300, 30, 30),
        followPointer: true,
      );
      expectInside(placed.reactions);
      expectInside(placed.menu);
    });
  });

  group('showAnchoredContextMenu', () {
    Future<void> openMenu(
      WidgetTester tester, {
      required Rect anchorRect,
      Offset? pointerPosition,
      bool alignEnd = false,
      List<AnchoredMenuAction<String>> moreActions = _moreActions,
      ValueChanged<Object?>? onResult,
    }) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  final result = await showAnchoredContextMenu<Object>(
                    context: context,
                    anchorRect: anchorRect,
                    pointerPosition: pointerPosition,
                    alignEnd: alignEnd,
                    reactionBar: TextButton(
                      onPressed: () => Navigator.of(context).pop('👍'),
                      child: const Text('👍'),
                    ),
                    actions: _actions,
                    moreActions: moreActions,
                    moreLabel: 'More',
                  );
                  onResult?.call(result);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    Rect menuRect(WidgetTester tester) =>
        tester.getRect(find.byType(Material).last);

    double rowHeight(WidgetTester tester) => tester
        .getSize(
          find.ancestor(of: find.text('Reply'), matching: find.byType(InkWell)),
        )
        .height;

    void expectOnScreen(Rect rect) {
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(420));
      expect(rect.bottom, lessThanOrEqualTo(860));
    }

    testWidgets('shows primary actions and folds the rest behind more', (
      tester,
    ) async {
      Object? result;
      await openMenu(
        tester,
        anchorRect: const Rect.fromLTWH(40, 300, 260, 60),
        onResult: (value) => result = value,
      );

      expect(find.text('Reply'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
      expect(find.text('More'), findsOneWidget);
      expect(find.text('Pin'), findsNothing);

      await tester.tap(find.text('More'));
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsNothing);
      expect(find.text('Pin'), findsOneWidget);
      expect(find.text('Report'), findsOneWidget);

      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsOneWidget);

      await tester.tap(find.text('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Report'));
      await tester.pumpAndSettle();
      expect(result, 'report');
    });

    testWidgets('inlines a single less frequent action', (tester) async {
      await openMenu(
        tester,
        anchorRect: const Rect.fromLTWH(40, 300, 260, 60),
        moreActions: [_moreActions.first],
      );

      expect(find.text('More'), findsNothing);
      expect(find.text('Pin'), findsOneWidget);
    });

    testWidgets('is a compact menu between 200 and 240 wide', (tester) async {
      await openMenu(tester, anchorRect: const Rect.fromLTWH(40, 300, 260, 60));

      final rect = menuRect(tester);
      expect(rect.width, inInclusiveRange(200, 240));
      expect(rowHeight(tester), 44);
    });

    testWidgets('stays on-screen for a bubble near the bottom', (tester) async {
      const anchor = Rect.fromLTWH(140, 780, 260, 60);
      await openMenu(tester, anchorRect: anchor, alignEnd: true);

      final menu = menuRect(tester);
      expectOnScreen(menu);
      expect(menu.bottom, lessThanOrEqualTo(anchor.top));
      expect(menu.right, anchor.right);
    });

    testWidgets('right click opens a dense menu at the pointer', (
      tester,
    ) async {
      await openMenu(
        tester,
        anchorRect: const Rect.fromLTWH(40, 300, 260, 60),
        pointerPosition: const Offset(120, 330),
      );

      final menu = menuRect(tester);
      expect(menu.left, 120);
      expect(menu.top, 330 + AnchoredContextMenuLayout.gap);
      expect(rowHeight(tester), 36);
    });

    testWidgets('pops reactions from the reaction bar', (tester) async {
      Object? result;
      await openMenu(
        tester,
        anchorRect: const Rect.fromLTWH(40, 300, 260, 60),
        onResult: (value) => result = value,
      );

      final pill = tester.getRect(find.text('👍'));
      expect(pill.bottom, lessThanOrEqualTo(300));
      await tester.tap(find.text('👍'));
      await tester.pumpAndSettle();
      expect(result, '👍');
    });

    testWidgets('Escape closes and arrow keys move between rows', (
      tester,
    ) async {
      Object? result = 'unset';
      await openMenu(
        tester,
        anchorRect: const Rect.fromLTWH(40, 300, 260, 60),
        pointerPosition: const Offset(120, 330),
        onResult: (value) => result = value,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(result, 'copy');

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsNothing);
      expect(result, isNull);
    });
  });
}
