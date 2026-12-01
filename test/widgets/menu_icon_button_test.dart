import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/menu_icon_button.dart';

import '../support/app_harness.dart';

void main() {
  Widget app(Widget child) => testApp(
    home: Scaffold(body: Center(child: child)),
  );

  testWidgets('the menu opens below the button and runs the chosen item', (
    tester,
  ) async {
    var presses = 0;
    await tester.pumpWidget(
      app(
        MenuIconButton(
          menuChildren: [
            MenuItemButton(onPressed: () => presses++, child: const Text('Go')),
          ],
        ),
      ),
    );

    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    final button = tester.getRect(find.byType(IconButton));
    expect(tester.getTopLeft(find.text('Go')).dy, greaterThan(button.bottom));

    await tester.tap(find.text('Go'));
    await tester.pumpAndSettle();
    expect(presses, 1);
    expect(find.text('Go'), findsNothing);
  });

  testWidgets('a disabled button opens nothing', (tester) async {
    await tester.pumpWidget(
      app(
        MenuIconButton(
          enabled: false,
          menuChildren: [
            MenuItemButton(onPressed: () {}, child: const Text('Go')),
          ],
        ),
      ),
    );

    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.text('Go'), findsNothing);
  });

  testWidgets('only the selected row has a check, and labels stay aligned', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        Column(
          children: [
            SelectableMenuItem(
              selected: true,
              onPressed: () {},
              child: const Text('One'),
            ),
            SelectableMenuItem(
              selected: false,
              onPressed: () {},
              child: const Text('Two'),
            ),
          ],
        ),
      ),
    );

    expect(find.byIcon(Icons.check), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('One')).dx,
      tester.getTopLeft(find.text('Two')).dx,
    );
  });

  testWidgets('screen readers hear which choice is selected', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      app(
        Column(
          children: [
            SelectableMenuItem(
              selected: true,
              onPressed: () {},
              child: const Text('Selected'),
            ),
            SelectableMenuItem(
              selected: false,
              onPressed: () {},
              child: const Text('Other'),
            ),
            const SelectableMenuItem(
              selected: false,
              onPressed: null,
              child: Text('Out of reach'),
            ),
          ],
        ),
      ),
    );

    expect(
      tester.getSemantics(find.text('Selected')),
      isSemantics(
        label: 'Selected',
        hasCheckedState: true,
        isChecked: true,
        isInMutuallyExclusiveGroup: true,
        hasEnabledState: true,
        isEnabled: true,
      ),
    );
    expect(
      tester.getSemantics(find.text('Other')),
      isSemantics(
        label: 'Other',
        hasCheckedState: true,
        isChecked: false,
        isInMutuallyExclusiveGroup: true,
        isEnabled: true,
      ),
    );
    expect(
      tester.getSemantics(find.text('Out of reach')),
      isSemantics(
        label: 'Out of reach',
        hasCheckedState: true,
        isChecked: false,
        isInMutuallyExclusiveGroup: true,
        hasEnabledState: true,
        isEnabled: false,
      ),
    );
    semantics.dispose();
  });

  group('keyboard', () {
    bool focusIsOn<T extends Widget>() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<T>() !=
        null;

    String? focusedLabel() {
      final item = FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<MenuItemButton>();
      return (item?.child as Text?)?.data;
    }

    Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    Future<void> pumpMenu(
      WidgetTester tester, {
      VoidCallback? onFirst,
      VoidCallback? onSecond,
    }) async {
      await tester.pumpWidget(
        app(
          MenuIconButton(
            menuChildren: [
              MenuItemButton(
                onPressed: onFirst ?? () {},
                child: const Text('First'),
              ),
              MenuItemButton(
                onPressed: onSecond ?? () {},
                child: const Text('Second'),
              ),
            ],
          ),
        ),
      );
      await press(tester, LogicalKeyboardKey.tab);
      expect(focusIsOn<IconButton>(), isTrue);
    }

    for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
      testWidgets('${key.keyLabel} opens the menu', (tester) async {
        await pumpMenu(tester);

        await press(tester, key);

        expect(find.text('First'), findsOneWidget);
      });
    }

    testWidgets('arrows move through the items and Enter runs one', (
      tester,
    ) async {
      var presses = 0;
      await pumpMenu(tester, onSecond: () => presses++);

      await press(tester, LogicalKeyboardKey.enter);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(focusedLabel(), 'First');
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(focusedLabel(), 'Second');
      await press(tester, LogicalKeyboardKey.enter);

      expect(presses, 1);
      expect(find.text('Second'), findsNothing);
      expect(focusIsOn<IconButton>(), isTrue);
    });

    testWidgets('Escape closes the menu and focus returns to the button', (
      tester,
    ) async {
      await pumpMenu(tester);

      await press(tester, LogicalKeyboardKey.enter);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(focusedLabel(), 'First');
      await press(tester, LogicalKeyboardKey.escape);

      expect(find.text('First'), findsNothing);
      expect(focusIsOn<IconButton>(), isTrue);
    });

    testWidgets('an item that opens a dialog hands focus to the dialog, which '
        'gives it back to the button', (tester) async {
      await pumpMenu(
        tester,
        onFirst: () => showDialog<void>(
          context: tester.element(find.byType(MenuIconButton)),
          builder: (context) =>
              const AlertDialog(content: TextField(autofocus: true)),
        ),
      );

      await press(tester, LogicalKeyboardKey.enter);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      expect(focusIsOn<TextField>(), isTrue);

      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(AlertDialog), findsNothing);
      expect(focusIsOn<IconButton>(), isTrue);
    });
  });
}
