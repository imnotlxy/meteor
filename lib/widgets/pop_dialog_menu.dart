import 'dart:math' as math;

import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';

/// Shows a popup menu through `showGeneralDialog` with a fade-only transition
/// instead of the default top-down menu expansion.
///
/// With [opensAbove] the menu ends at the top of [position] instead of
/// starting there, for buttons at the bottom of the screen whatever the
/// number of items.
Future<T?> showPopDialogMenu<T>({
  required BuildContext context,
  required RelativeRect position,
  required List<PopupMenuEntry<T>> items,
  bool opensAbove = false,
  BoxConstraints? constraints,
  EdgeInsetsGeometry padding = const EdgeInsets.symmetric(vertical: 8),
  ShapeBorder? shape,
  Clip clipBehavior = Clip.antiAlias,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (context, animation, secondaryAnimation) {
      return _PopDialogMenuRoute<T>(
        position: position,
        items: items,
        opensAbove: opensAbove,
        constraints: constraints,
        padding: padding,
        shape: shape,
        clipBehavior: clipBehavior,
      );
    },
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curvedAnimation = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(opacity: curvedAnimation, child: child);
    },
  );
}

/// Joins non-empty item groups with Material 3 group dividers.
List<PopupMenuEntry<T>> popDialogMenuGroups<T>(
  List<List<PopupMenuEntry<T>>> groups,
) {
  final entries = <PopupMenuEntry<T>>[];
  for (final group in groups.where((group) => group.isNotEmpty)) {
    if (entries.isNotEmpty) {
      entries.add(const PopupMenuDivider(height: 16));
    }
    entries.addAll(group);
  }
  return entries;
}

/// A Material 3 menu row: a leading icon and a label, 48dp tall on touch
/// platforms and 40dp on desktop. [destructive] tints the row with the error color.
class PopDialogMenuItem<T> extends PopupMenuItem<T> {
  static const _baseHeight = 48.0;

  final IconData icon;
  final String label;
  final bool destructive;

  const PopDialogMenuItem({
    super.key,
    required T super.value,
    required this.icon,
    required this.label,
    this.destructive = false,
    super.enabled,
  }) : super(
         height: 0,
         padding: const EdgeInsets.symmetric(horizontal: 12),
         child: null,
       );

  @override
  PopupMenuItemState<T, PopDialogMenuItem<T>> createState() =>
      _PopDialogMenuItemState<T>();
}

class _PopDialogMenuItemState<T>
    extends PopupMenuItemState<T, PopDialogMenuItem<T>> {
  static const _disabledOpacity = 0.38;

  @override
  Widget? buildChild() {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = widget.destructive
        ? colorScheme.error
        : colorScheme.onSurfaceVariant;
    final iconColor = widget.enabled
        ? foreground
        : colorScheme.onSurface.withValues(alpha: _disabledOpacity);
    final destructiveColor = widget.enabled
        ? colorScheme.error
        : colorScheme.error.withValues(alpha: _disabledOpacity);
    final minHeight =
        PopDialogMenuItem._baseHeight +
        _menuDensity(theme).baseSizeAdjustment.dy;

    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Row(
        children: [
          Icon(widget.icon, size: 24, color: iconColor),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              widget.label,
              style: widget.destructive
                  ? theme.textTheme.labelLarge?.copyWith(
                      color: destructiveColor,
                    )
                  : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// The app theme pins standard density so buttons and fields keep their
/// Material 3 size on desktop, but pointer-driven menus should stay dense
/// like native desktop menus.
VisualDensity _menuDensity(ThemeData theme) {
  return switch (theme.platform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => VisualDensity.compact,
    _ => theme.visualDensity,
  };
}

class _PopDialogMenuRoute<T> extends StatelessWidget {
  static const _edgePadding = 8.0;

  final RelativeRect position;
  final List<PopupMenuEntry<T>> items;
  final bool opensAbove;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry padding;
  final ShapeBorder? shape;
  final Clip clipBehavior;

  const _PopDialogMenuRoute({
    required this.position,
    required this.items,
    required this.opensAbove,
    required this.constraints,
    required this.padding,
    required this.shape,
    required this.clipBehavior,
  });

  @override
  Widget build(BuildContext context) {
    final safeArea = MediaQuery.paddingOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final screenPadding = EdgeInsets.fromLTRB(
      safeArea.left + _edgePadding,
      safeArea.top + _edgePadding,
      safeArea.right + _edgePadding,
      math.max(safeArea.bottom, viewInsets.bottom) + _edgePadding,
    );
    final menuConstraints =
        constraints ?? const BoxConstraints(minWidth: 112, maxWidth: 280);

    return CustomSingleChildLayout(
      delegate: _PopDialogMenuLayoutDelegate(
        position: position,
        opensAbove: opensAbove,
        screenPadding: screenPadding,
      ),
      child: Material(
        color: Theme.of(context).colorScheme.surfaceContainer,
        elevation: 3,
        shadowColor: Theme.of(context).colorScheme.shadow,
        shape:
            shape ??
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        clipBehavior: clipBehavior,
        child: LayoutBuilder(
          builder: (context, available) {
            // The requested width may exceed a narrow phone screen; never let
            // the menu grow past the space the layout delegate hands us.
            final availableWidth = available.maxWidth;
            final fittedConstraints = BoxConstraints(
              minWidth: math.min(menuConstraints.minWidth, availableWidth),
              maxWidth: math.min(menuConstraints.maxWidth, availableWidth),
            );
            return ConstrainedBox(
              constraints: fittedConstraints,
              child: IntrinsicWidth(
                child: Semantics(
                  role: SemanticsRole.menu,
                  explicitChildNodes: true,
                  child: SingleChildScrollView(
                    padding: padding,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: items,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Anchors the menu at the tap position, then shifts it back on-screen using
/// the child's real laid-out size rather than an estimate, so items can never
/// end up outside the visible (and tappable) area. When the menu is taller
/// than the screen it is capped to the available height and scrolls.
class _PopDialogMenuLayoutDelegate extends SingleChildLayoutDelegate {
  final RelativeRect position;
  final bool opensAbove;
  final EdgeInsets screenPadding;

  const _PopDialogMenuLayoutDelegate({
    required this.position,
    required this.opensAbove,
    required this.screenPadding,
  });

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints(
      maxWidth: math.max(0, constraints.maxWidth - screenPadding.horizontal),
      maxHeight: math.max(0, constraints.maxHeight - screenPadding.vertical),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final maxLeft = math.max(
      screenPadding.left,
      size.width - screenPadding.right - childSize.width,
    );
    final maxTop = math.max(
      screenPadding.top,
      size.height - screenPadding.bottom - childSize.height,
    );
    final top = opensAbove ? position.top - childSize.height : position.top;
    return Offset(
      position.left.clamp(screenPadding.left, maxLeft),
      top.clamp(screenPadding.top, maxTop),
    );
  }

  @override
  bool shouldRelayout(_PopDialogMenuLayoutDelegate oldDelegate) {
    return position != oldDelegate.position ||
        opensAbove != oldDelegate.opensAbove ||
        screenPadding != oldDelegate.screenPadding;
  }
}
