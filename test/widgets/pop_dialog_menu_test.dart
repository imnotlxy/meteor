import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

void main() {
  Future<void> openMenu(
    WidgetTester tester,
    List<PopupMenuEntry<String>> items, {
    VisualDensity visualDensity = VisualDensity.standard,
    TargetPlatform platform = TargetPlatform.android,
    ValueChanged<String?>? onResult,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(visualDensity: visualDensity, platform: platform),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final result = await showPopDialogMenu<String>(
                context: context,
                position: const RelativeRect.fromLTRB(10, 10, 10, 10),
                items: items,
              );
              onResult?.call(result);
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('items are 48dp tall on touch platforms and dense on desktop', (
    tester,
  ) async {
    const items = [
      PopDialogMenuItem(value: 'a', icon: Icons.reply, label: 'Reply'),
    ];
    await openMenu(tester, items);
    expect(tester.getSize(find.byType(PopDialogMenuItem<String>)).height, 48);

    await tester.tapAt(const Offset(500, 500));
    await tester.pumpAndSettle();
    await openMenu(tester, items, visualDensity: VisualDensity.compact);
    expect(tester.getSize(find.byType(PopDialogMenuItem<String>)).height, 40);

    await tester.tapAt(const Offset(500, 500));
    await tester.pumpAndSettle();
    await openMenu(tester, items, platform: TargetPlatform.linux);
    expect(tester.getSize(find.byType(PopDialogMenuItem<String>)).height, 40);
  });

  testWidgets('destructive items use the error color', (tester) async {
    await openMenu(tester, const [
      PopDialogMenuItem(
        value: 'delete',
        icon: Icons.delete_outline,
        label: 'Delete',
        destructive: true,
      ),
    ]);
    final colorScheme = Theme.of(tester.element(find.text('Delete')))
        .colorScheme;
    expect(
      tester.widget<Icon>(find.byIcon(Icons.delete_outline)).color,
      colorScheme.error,
    );
    expect(
      tester.widget<Text>(find.text('Delete')).style?.color,
      colorScheme.error,
    );
  });

  testWidgets('tapping an enabled item returns its value', (tester) async {
    String? result;
    await openMenu(tester, const [
      PopDialogMenuItem(
        value: 'off',
        icon: Icons.block,
        label: 'Disabled',
        enabled: false,
      ),
      PopDialogMenuItem(value: 'on', icon: Icons.check, label: 'Enabled'),
    ], onResult: (value) => result = value);
    await tester.tap(find.text('Disabled'));
    await tester.pumpAndSettle();
    expect(find.text('Enabled'), findsOneWidget);

    await tester.tap(find.text('Enabled'));
    await tester.pumpAndSettle();
    expect(result, 'on');
  });

  test('groups are joined with dividers and empty groups are dropped', () {
    const item = PopDialogMenuItem(value: 'a', icon: Icons.reply, label: 'A');
    final entries = popDialogMenuGroups<String>([
      [item],
      [],
      [item, item],
    ]);
    expect(entries, hasLength(4));
    expect(entries[1], isA<PopupMenuDivider>());
  });
}
