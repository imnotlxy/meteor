import 'package:material_ui/material_ui.dart';

/// The contents of a menu row: a leading icon, a label and an optional
/// [trailing] icon, the same size on every platform so that a menu looks alike
/// whether a long press, a right click or a button opened it. The caller wraps
/// it in whatever makes it tappable. [destructive] tints the row with the
/// error color.
class MenuRow extends StatelessWidget {
  static const _minHeight = 44.0;
  static const _iconSize = 20.0;
  static const _disabledOpacity = 0.38;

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
      alpha: _disabledOpacity,
    );
    final Color labelColor;
    final Color iconColor;
    if (destructive) {
      labelColor = enabled
          ? colorScheme.error
          : colorScheme.error.withValues(alpha: _disabledOpacity);
      iconColor = enabled ? colorScheme.error : disabledColor;
    } else {
      labelColor = enabled ? colorScheme.onSurface : disabledColor;
      iconColor = enabled ? colorScheme.onSurfaceVariant : disabledColor;
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: _minHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            Icon(icon, size: _iconSize, color: iconColor),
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
                size: _iconSize,
                color: colorScheme.onSurfaceVariant,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
