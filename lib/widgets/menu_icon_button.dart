import 'package:material_ui/material_ui.dart';

import 'menu_row.dart';
import 'close_menu_on_back.dart';

/// An icon button opening a Material 3 menu of [MenuItemButton]s just below
/// itself, so the menu never covers the button that opened it.
class MenuIconButton extends StatelessWidget {
  final Widget icon;
  final String? tooltip;
  final bool enabled;
  final List<Widget> menuChildren;

  const MenuIconButton({
    super.key,
    this.icon = const Icon(Icons.more_vert),
    this.tooltip,
    this.enabled = true,
    required this.menuChildren,
  });

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      menuChildren: menuChildren,
      builder: (context, controller, child) => CloseMenuOnBack(
        child: IconButton(
          icon: icon,
          tooltip: tooltip ?? MaterialLocalizations.of(context).showMenuTooltip,
          onPressed: enabled ? () => toggleMenu(controller) : null,
        ),
      ),
    );
  }
}

void toggleMenu(MenuController controller) {
  controller.isOpen ? controller.close() : controller.open();
}

/// A menu row of a single choice. Unselected rows keep the width of the check
/// so that the labels stay aligned.
class SelectableMenuItem extends StatelessWidget {
  final bool selected;
  final VoidCallback? onPressed;
  final Widget child;

  const SelectableMenuItem({
    super.key,
    required this.selected,
    required this.onPressed,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return MenuItemButton(
      // Sits on the icon because the button merges its subtree into one node,
      // which semantics around the whole button would stay outside of. A
      // menu item role needs a menu role above it, which MenuAnchor lacks.
      leadingIcon: Semantics(
        checked: selected,
        inMutuallyExclusiveGroup: true,
        child: SizedBox.square(
          dimension: MenuRow.iconSize,
          child: selected ? const Icon(Icons.check) : null,
        ),
      ),
      onPressed: onPressed,
      child: child,
    );
  }
}

/// The style of a menu row whose action is destructive.
ButtonStyle destructiveMenuItemStyle(ColorScheme colorScheme) {
  return MenuItemButton.styleFrom(
    foregroundColor: colorScheme.error,
    iconColor: colorScheme.error,
    disabledForegroundColor: colorScheme.error.withValues(
      alpha: MenuRow.disabledOpacity,
    ),
    disabledIconColor: colorScheme.onSurface.withValues(
      alpha: MenuRow.disabledOpacity,
    ),
  );
}
