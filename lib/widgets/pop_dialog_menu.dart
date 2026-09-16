import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Shows a popup menu through `showGeneralDialog` with a fade-only transition
/// instead of the default top-down menu expansion.
Future<T?> showPopDialogMenu<T>({
  required BuildContext context,
  required RelativeRect position,
  required List<PopupMenuEntry<T>> items,
  BoxConstraints? constraints,
  ShapeBorder? shape,
  Clip clipBehavior = Clip.none,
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
        constraints: constraints,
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

class _PopDialogMenuRoute<T> extends StatelessWidget {
  static const _edgePadding = 8.0;

  final RelativeRect position;
  final List<PopupMenuEntry<T>> items;
  final BoxConstraints? constraints;
  final ShapeBorder? shape;
  final Clip clipBehavior;

  const _PopDialogMenuRoute({
    required this.position,
    required this.items,
    required this.constraints,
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
        screenPadding: screenPadding,
      ),
      child: Material(
        color: Theme.of(context).colorScheme.surfaceContainer,
        elevation: 8,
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
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: items,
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
  final EdgeInsets screenPadding;

  const _PopDialogMenuLayoutDelegate({
    required this.position,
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
    return Offset(
      position.left.clamp(screenPadding.left, maxLeft),
      position.top.clamp(screenPadding.top, maxTop),
    );
  }

  @override
  bool shouldRelayout(_PopDialogMenuLayoutDelegate oldDelegate) {
    return position != oldDelegate.position ||
        screenPadding != oldDelegate.screenPadding;
  }
}
