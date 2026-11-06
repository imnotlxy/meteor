import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/settings_group.dart';

Future<ColorScheme> _pump(WidgetTester tester, Widget group) async {
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: group)));
  return Theme.of(tester.element(find.byType(SettingsGroup))).colorScheme;
}

Color? _titleColor(WidgetTester tester, String title) =>
    tester.widget<Text>(find.text(title)).style?.color;

void main() {
  testWidgets('a group title uses the primary color', (tester) async {
    final colors = await _pump(
      tester,
      const SettingsGroup(title: 'General', children: [Text('Row')]),
    );

    expect(_titleColor(tester, 'General'), colors.primary);
  });

  testWidgets('a group of destructive actions can color its title', (
    tester,
  ) async {
    const danger = Color(0xFFAA0000);
    await _pump(
      tester,
      const SettingsGroup(
        title: 'Danger zone',
        titleColor: danger,
        children: [Text('Row')],
      ),
    );

    expect(_titleColor(tester, 'Danger zone'), danger);
  });

  group('a sliver group', () {
    Future<Set<int>> pumpRows(WidgetTester tester, int count) async {
      final built = <int>{};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsSliverView(
              slivers: [
                SliverSettingsGroup(
                  title: 'Devices',
                  itemCount: count,
                  itemBuilder: (context, index) {
                    built.add(index);
                    return SizedBox(height: 72, child: Text('Row $index'));
                  },
                ),
              ],
            ),
          ),
        ),
      );
      return built;
    }

    BorderRadius cornersOf(WidgetTester tester, String row) {
      final card = tester.widget<Material>(
        find
            .ancestor(of: find.text(row), matching: find.byType(Material))
            .first,
      );
      return (card.shape! as RoundedRectangleBorder).borderRadius
          as BorderRadius;
    }

    testWidgets('its title lines up with the rows, as in a plain group', (
      tester,
    ) async {
      await pumpRows(tester, 2);

      final card = find
          .ancestor(of: find.text('Row 0'), matching: find.byType(Material))
          .first;
      expect(
        tester.getTopLeft(find.text('Devices')).dx,
        tester.getTopLeft(card).dx + 16,
      );
    });

    testWidgets('builds only the rows near the screen', (tester) async {
      final built = await pumpRows(tester, 500);

      expect(built, contains(0));
      expect(built.length, lessThan(50));

      await tester.scrollUntilVisible(
        find.text('Row 499'),
        2000,
        scrollable: find.byType(Scrollable),
      );
      expect(find.text('Row 499'), findsOneWidget);
    });

    testWidgets('rounds only the outer corners of its rows', (tester) async {
      await pumpRows(tester, 3);

      const round = Radius.circular(20);
      expect(cornersOf(tester, 'Row 0').topLeft, round);
      expect(cornersOf(tester, 'Row 0').bottomLeft, Radius.zero);
      expect(cornersOf(tester, 'Row 1').topLeft, Radius.zero);
      expect(cornersOf(tester, 'Row 1').bottomLeft, Radius.zero);
      expect(cornersOf(tester, 'Row 2').topLeft, Radius.zero);
      expect(cornersOf(tester, 'Row 2').bottomLeft, round);
    });

    testWidgets('a single row is round on both ends', (tester) async {
      await pumpRows(tester, 1);

      expect(cornersOf(tester, 'Row 0').topLeft, const Radius.circular(20));
      expect(cornersOf(tester, 'Row 0').bottomLeft, const Radius.circular(20));
    });

    testWidgets('without rows only the title remains', (tester) async {
      await pumpRows(tester, 0);

      expect(find.text('Devices'), findsOneWidget);
      expect(find.byType(Text), findsOneWidget);
    });
  });
}
