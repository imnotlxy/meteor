import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';
import 'package:meteor/widgets/menu_icon_button.dart';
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

  ThemeData appTheme(TargetPlatform platform, Brightness brightness) {
    return buildAppTheme(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.indigo,
        brightness: brightness,
      ),
    ).copyWith(platform: platform);
  }

  Future<void> pumpOpener(
    WidgetTester tester,
    TargetPlatform platform,
    Brightness brightness,
    void Function(BuildContext context) onOpen,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(platform, brightness),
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
    final iconTheme = IconTheme.of(tester.element(find.byIcon(icon)));
    return (
      height: tester.getSize(row).height,
      iconSize: iconWidget.size ?? iconTheme.size!,
      iconColor: iconWidget.color ?? iconTheme.color,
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

  for (final platform in [TargetPlatform.android, TargetPlatform.linux]) {
    for (final brightness in Brightness.values) {
      testWidgets('a MenuItemButton has the row of the long press menu on '
          '${platform.name} in ${brightness.name}', (tester) async {
        const reply = 'Reply';
        const delete = 'Delete';
        const waiting = 'Waiting';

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
              PopDialogMenuItem(
                value: waiting,
                icon: Icons.logout,
                label: waiting,
                destructive: true,
                enabled: false,
              ),
            ],
          );
        });
        final menuReply = lookOf(tester, reply, Icons.reply);
        final menuDelete = lookOf(tester, delete, Icons.delete_outline);
        final menuWaiting = lookOf(tester, waiting, Icons.logout);

        await tester.tapAt(const Offset(790, 590));
        await tester.pumpAndSettle();

        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(platform, brightness),
            builder: (context, child) => MenuRowButtonTheme(child: child!),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  final destructive = destructiveMenuItemStyle(
                    Theme.of(context).colorScheme,
                  );
                  return MenuIconButton(
                    menuChildren: [
                      MenuItemButton(
                        leadingIcon: const Icon(Icons.reply),
                        onPressed: () {},
                        child: const Text(reply),
                      ),
                      MenuItemButton(
                        leadingIcon: const Icon(Icons.delete_outline),
                        style: destructive,
                        onPressed: () {},
                        child: const Text(delete),
                      ),
                      MenuItemButton(
                        leadingIcon: const Icon(Icons.logout),
                        style: destructive,
                        child: const Text(waiting),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await tester.tap(find.byType(IconButton));
        await tester.pumpAndSettle();

        expect(lookOf(tester, reply, Icons.reply), menuReply);
        expect(lookOf(tester, delete, Icons.delete_outline), menuDelete);
        expect(lookOf(tester, waiting, Icons.logout), menuWaiting);
        expect(
          tester.getTopLeft(find.text(delete)).dy -
              tester.getTopLeft(find.text(reply)).dy,
          menuReply.height,
          reason: 'rows must not be padded apart beyond their ink',
        );
      });
    }
  }

  testWidgets('a selectable row lines its label up with an icon row', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(TargetPlatform.linux, Brightness.light),
        builder: (context, child) => MenuRowButtonTheme(child: child!),
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableMenuItem(
                selected: true,
                onPressed: () {},
                child: const Text('Chosen'),
              ),
              MenuItemButton(
                leadingIcon: const Icon(Icons.reply),
                onPressed: () {},
                child: const Text('Reply'),
              ),
            ],
          ),
        ),
      ),
    );

    expect(
      tester.getTopLeft(find.text('Chosen')).dx,
      tester.getTopLeft(find.text('Reply')).dx,
    );
    expect(
      tester.getSize(find.byIcon(Icons.check)),
      const Size.square(MenuRow.iconSize),
    );
  });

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
