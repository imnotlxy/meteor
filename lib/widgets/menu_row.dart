import 'package:material_ui/material_ui.dart';

/// Gives every [MenuItemButton] below it the look of a [MenuRow], keeping the
/// focus handling and semantics of [MenuAnchor]. It is a widget and not part of
/// the app's [ThemeData] because only `Theme.of` knows the text size and height
/// for the locale.
class MenuRowButtonTheme extends StatelessWidget {
  final Widget child;

  const MenuRowButtonTheme({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return MenuButtonTheme(
      data: MenuButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(
            Size(64, MenuRow._minHeight),
          ),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: MenuRow._horizontalPadding),
          ),
          iconSize: const WidgetStatePropertyAll(MenuRow.iconSize),
          textStyle: WidgetStatePropertyAll(
            Theme.of(context).textTheme.bodyMedium,
          ),
          // Touch platforms would otherwise pad every row to 48.
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      child: child,
    );
  }
}

/// The contents of a menu row: a leading icon, a label and an optional
/// [trailing] icon, the same size on every platform so that a menu looks alike
/// whether a long press, a right click or a button opened it. The caller wraps
/// it in whatever makes it tappable. [destructive] tints the row with the
/// error color.
class MenuRow extends StatelessWidget {
  static const iconSize = 20.0;
  static const disabledOpacity = 0.38;
  static const _minHeight = 44.0;
  static const _horizontalPadding = 12.0;

  final IconData icon;
  final String label;
  final IconData? trailing;
  final bool destructive;
  final bool enabled;

  const MenuRow({
    super.key,
    required this.icon,
    required this.label,
    this.trailing,
    this.destructive = false,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final disabledColor = colorScheme.onSurface.withValues(
      alpha: disabledOpacity,
    );
    final Color labelColor;
    final Color iconColor;
    if (destructive) {
      labelColor = enabled
          ? colorScheme.error
          : colorScheme.error.withValues(alpha: disabledOpacity);
      iconColor = enabled ? colorScheme.error : disabledColor;
    } else {
      labelColor = enabled ? colorScheme.onSurface : disabledColor;
      iconColor = enabled ? colorScheme.onSurfaceVariant : disabledColor;
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: _minHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: _horizontalPadding),
        child: Row(
          children: [
            Icon(icon, size: iconSize, color: iconColor),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                style: theme.textTheme.bodyMedium?.copyWith(color: labelColor),
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              Icon(
                trailing,
                size: iconSize,
                color: colorScheme.onSurfaceVariant,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
