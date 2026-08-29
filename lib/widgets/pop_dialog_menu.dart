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
    final size = MediaQuery.sizeOf(context);
    final menuConstraints =
        constraints ?? const BoxConstraints(minWidth: 112, maxWidth: 280);
    final menuWidth = menuConstraints.maxWidth.isFinite
        ? menuConstraints.maxWidth
        : menuConstraints.minWidth;
    final menuHeight = items.fold<double>(
      0,
      (height, item) => height + item.height,
    );

    final left = position.left.clamp(
      _edgePadding,
      (size.width - menuWidth - _edgePadding).clamp(_edgePadding, size.width),
    );
    final top = position.top.clamp(
      _edgePadding,
      (size.height - menuHeight - _edgePadding).clamp(
        _edgePadding,
        size.height,
      ),
    );

    return Stack(
      children: [
        Positioned(
          left: left.toDouble(),
          top: top.toDouble(),
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainer,
            elevation: 8,
            shadowColor: Theme.of(context).colorScheme.shadow,
            shape:
                shape ??
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            clipBehavior: clipBehavior,
            child: ConstrainedBox(
              constraints: menuConstraints,
              child: IntrinsicWidth(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: items,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
