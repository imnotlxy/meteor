import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';
import 'package:meteor/widgets/menu_row.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

typedef _RowLook = ({
  double height,
  double iconSize,
  Color? iconColor,
  double labelStart,
  TextStyle? labelStyle,
});

void main() {
  const open = 'open';

  Future<void> pumpOpener(
    WidgetTester tester,
    TargetPlatform platform,
    Brightness brightness,
    void Function(BuildContext context) onOpen,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.indigo,
            brightness: brightness,
          ),
        ).copyWith(platform: platform),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => onOpen(context),
              child: const Text(open),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text(open));
    await tester.pumpAndSettle();
  }

  _RowLook lookOf(WidgetTester tester, String label, IconData icon) {
    final row = find.ancestor(
      of: find.text(label),
      matching: find.byType(InkWell),
    );
    final paragraph = tester.renderObject<RenderParagraph>(find.text(label));
    final iconWidget = tester.widget<Icon>(find.byIcon(icon));
    return (
      height: tester.getSize(row).height,
      iconSize: iconWidget.size!,
      iconColor: iconWidget.color,
      labelStart:
          tester.getTopLeft(find.text(label)).dx - tester.getTopLeft(row).dx,
      labelStyle: paragraph.text.style,
    );
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.linux]) {
    for (final brightness in Brightness.values) {
      testWidgets('a button menu has the rows of the long press menu on '
          '${platform.name} in ${brightness.name}', (tester) async {
        const reply = 'Reply';
        const delete = 'Delete';

        await pumpOpener(tester, platform, brightness, (context) {
          showAnchoredContextMenu<String>(
            context: context,
            anchorRect: const Rect.fromLTWH(40, 200, 200, 60),
            actions: const [
              AnchoredMenuAction(value: reply, icon: Icons.reply, label: reply),
              AnchoredMenuAction(
                value: delete,
                icon: Icons.delete_outline,
                label: delete,
                destructive: true,
              ),
            ],
            moreLabel: 'More',
          );
        });
        final longPressReply = lookOf(tester, reply, Icons.reply);
        final longPressDelete = lookOf(tester, delete, Icons.delete_outline);

        await tester.tapAt(const Offset(790, 590));
        await tester.pumpAndSettle();

        await pumpOpener(tester, platform, brightness, (context) {
          showPopDialogMenu<String>(
            context: context,
            position: const RelativeRect.fromLTRB(10, 10, 10, 10),
            items: const [
              PopDialogMenuItem(value: reply, icon: Icons.reply, label: reply),
              PopDialogMenuItem(
                value: delete,
                icon: Icons.delete_outline,
                label: delete,
                destructive: true,
              ),
            ],
          );
        });

        expect(lookOf(tester, reply, Icons.reply), longPressReply);
        expect(lookOf(tester, delete, Icons.delete_outline), longPressDelete);
      });
    }
  }

  group('MenuRow', () {
    Future<ColorScheme> pumpRow(WidgetTester tester, MenuRow row) async {
      final theme = buildAppTheme(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(body: row),
        ),
      );
      return theme.colorScheme;
    }

    testWidgets('fades a disabled row and keeps a destructive one red', (
      tester,
    ) async {
      final colorScheme = await pumpRow(
        tester,
        const MenuRow(
          icon: Icons.logout,
          label: 'Leave',
          destructive: true,
          enabled: false,
        ),
      );

      expect(
        tester.widget<Text>(find.text('Leave')).style?.color,
        colorScheme.error.withValues(alpha: 0.38),
      );
      expect(
        tester.widget<Icon>(find.byIcon(Icons.logout)).color,
        colorScheme.onSurface.withValues(alpha: 0.38),
      );
    });

    testWidgets('fades a disabled plain row', (tester) async {
      final colorScheme = await pumpRow(
        tester,
        const MenuRow(icon: Icons.push_pin, label: 'Pin', enabled: false),
      );

      expect(
        tester.widget<Text>(find.text('Pin')).style?.color,
        colorScheme.onSurface.withValues(alpha: 0.38),
      );
    });

    testWidgets('places the trailing icon after the label', (tester) async {
      await pumpRow(
        tester,
        const MenuRow(
          icon: Icons.more_horiz,
          label: 'More',
          trailing: Icons.chevron_right,
        ),
      );

      expect(
        tester.getTopLeft(find.byIcon(Icons.chevron_right)).dx,
        greaterThan(tester.getTopRight(find.text('More')).dx),
      );
    });
  });
}
