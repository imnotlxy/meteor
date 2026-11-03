import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'anchored_overlay_layout.dart';

/// One row of an [showAnchoredContextMenu] menu.
class AnchoredMenuAction<T> {
  final T value;
  final IconData icon;
  final String label;
  final bool destructive;

  const AnchoredMenuAction({
    required this.value,
    required this.icon,
    required this.label,
    this.destructive = false,
  });
}

/// Shows a compact context menu next to [anchorRect], with an optional
/// [reactionBar] floating as a separate pill beside it.
///
/// Touch mode ([pointerPosition] is null, e.g. a long press) dims the screen
/// except for [anchorRect], puts the pill above the anchor and the menu below
/// it, and moves them around the anchor when the screen edge is too close.
/// Pointer mode (a right click) opens at the pointer without a scrim, like a
/// desktop menu. [moreActions] are folded into a "more" page of the same menu,
/// unless there is only one of them, which is not worth the extra step.
/// With [anchor], the menu keeps to the widget [anchorRect] and
/// [pointerPosition] were taken from while it moves, for example when the
/// keyboard closes and the timeline slides down.
/// Pops with the selected value, or with whatever the reaction bar pops.
Future<T?> showAnchoredContextMenu<T>({
  required BuildContext context,
  required Rect anchorRect,
  MenuAnchorTracker? anchor,
  Offset? pointerPosition,
  bool alignEnd = false,
  Widget? reactionBar,
  required List<AnchoredMenuAction<T>> actions,
  List<AnchoredMenuAction<T>> moreActions = const [],
  required String moreLabel,
  double anchorRadius = 18,
}) {
  final foldMore = moreActions.length > 1;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (context, animation, secondaryAnimation) {
      return AnchoredContextMenu<T>(
        animation: animation,
        anchorRect: anchorRect,
        anchor: anchor,
        pointerPosition: pointerPosition,
        alignEnd: alignEnd,
        anchorRadius: anchorRadius,
        reactionBar: reactionBar,
        actions: foldMore ? actions : [...actions, ...moreActions],
        moreActions: foldMore ? moreActions : const [],
        moreLabel: moreLabel,
      );
    },
  );
}

/// The route body of [showAnchoredContextMenu]: the scrim, the reaction pill
/// and the action menu, positioned by [AnchoredContextMenuLayout].
class AnchoredContextMenu<T> extends StatelessWidget {
  static const edgePadding = 8.0;
  static const _scrimOpacity = 0.32;

  final Animation<double> animation;
  final Rect anchorRect;
  final MenuAnchorTracker? anchor;
  final Offset? pointerPosition;
  final bool alignEnd;
  final double anchorRadius;
  final Widget? reactionBar;
  final List<AnchoredMenuAction<T>> actions;
  final List<AnchoredMenuAction<T>> moreActions;
  final String moreLabel;

  const AnchoredContextMenu({
    super.key,
    required this.animation,
    required this.anchorRect,
    this.anchor,
    required this.pointerPosition,
    required this.alignEnd,
    required this.anchorRadius,
    required this.reactionBar,
    required this.actions,
    required this.moreActions,
    required this.moreLabel,
  });

  bool get _isTouch => pointerPosition == null;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final safeArea = MediaQuery.paddingOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final screenPadding = EdgeInsets.fromLTRB(
      safeArea.left + edgePadding,
      safeArea.top + edgePadding,
      safeArea.right + edgePadding,
      math.max(safeArea.bottom, viewInsets.bottom) + edgePadding,
    );
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    final scale = Tween<double>(begin: 0.92, end: 1).animate(curved);
    final pointer = pointerPosition;
    final bar = reactionBar;

    return AnchoredOverlayLayout(
      delegate: _AnchoredContextMenuDelegate(
        anchorRect: anchorRect,
        pointerPosition: pointer,
        alignEnd: alignEnd,
        screenPadding: screenPadding,
        hasReactionBar: bar != null,
        scrim: _isTouch
            ? _Scrim(
                color: colorScheme.scrim.withValues(alpha: _scrimOpacity),
                opacity: curved,
                radius: Radius.circular(anchorRadius),
              )
            : null,
        anchor: anchor,
      ),
      children: [
        if (bar != null)
          FadeTransition(
            opacity: curved,
            child: ScaleTransition(
              scale: scale,
              child: _ReactionPill(child: bar),
            ),
          ),
        FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: scale,
            child: _ActionMenu<T>(
              actions: actions,
              moreActions: moreActions,
              moreLabel: moreLabel,
              dense: !_isTouch,
            ),
          ),
        ),
      ],
    );
  }
}

/// Where the reaction pill and the menu go, relative to [anchor] and
/// within [bounds]. Pure geometry so it can be tested without widgets.
///
/// Preference order: pill above and menu below the anchor (split), both
/// below, both above (menu next to the anchor), and finally both stacked and
/// clamped on-screen over the anchor when it is too tall for either side.
class AnchoredContextMenuLayout {
  static const gap = 8.0;

  final Offset? reactionOffset;
  final Offset menuOffset;

  const AnchoredContextMenuLayout({
    required this.reactionOffset,
    required this.menuOffset,
  });

  factory AnchoredContextMenuLayout.compute({
    required Rect bounds,
    required Rect anchor,
    required Size menuSize,
    Size? reactionSize,
    bool alignEnd = false,
    bool followPointer = false,
  }) {
    final reactionHeight = reactionSize == null ? 0.0 : reactionSize.height;
    final reactionBlock = reactionSize == null ? 0.0 : reactionHeight + gap;
    final spaceAbove = anchor.top - gap - bounds.top;
    final spaceBelow = bounds.bottom - anchor.bottom - gap;
    final menuHeight = menuSize.height;

    double reactionTop;
    double menuTop;
    if (spaceAbove >= reactionHeight && spaceBelow >= menuHeight) {
      reactionTop = anchor.top - gap - reactionHeight;
      menuTop = anchor.bottom + gap;
    } else if (spaceBelow >= reactionBlock + menuHeight) {
      reactionTop = anchor.bottom + gap;
      menuTop = reactionTop + reactionBlock;
    } else if (spaceAbove >= reactionBlock + menuHeight) {
      menuTop = anchor.top - gap - menuHeight;
      reactionTop = menuTop - reactionBlock;
    } else {
      final groupHeight = reactionBlock + menuHeight;
      final preferredTop = spaceBelow >= spaceAbove
          ? anchor.bottom + gap - reactionBlock
          : anchor.top - gap - groupHeight;
      reactionTop = _clamp(
        preferredTop,
        bounds.top,
        bounds.bottom - groupHeight,
      );
      menuTop = reactionTop + reactionBlock;
    }

    double horizontalStart(double width) {
      final double left;
      if (followPointer) {
        left = anchor.left + width <= bounds.right
            ? anchor.left
            : anchor.left - width;
      } else {
        left = alignEnd ? anchor.right - width : anchor.left;
      }
      return _clamp(left, bounds.left, bounds.right - width);
    }

    return AnchoredContextMenuLayout(
      reactionOffset: reactionSize == null
          ? null
          : Offset(horizontalStart(reactionSize.width), reactionTop),
      menuOffset: Offset(horizontalStart(menuSize.width), menuTop),
    );
  }

  static double _clamp(double value, double min, double max) {
    return value.clamp(min, math.max(min, max));
  }
}

/// The dimming around the anchor in touch mode, fading in with [opacity].
class _Scrim {
  final Color color;
  final Animation<double> opacity;
  final Radius radius;

  const _Scrim({
    required this.color,
    required this.opacity,
    required this.radius,
  });
}

class _AnchoredContextMenuDelegate extends AnchoredOverlayDelegate {
  final Rect anchorRect;
  final Offset? pointerPosition;
  final bool alignEnd;
  final EdgeInsets screenPadding;
  final bool hasReactionBar;
  final _Scrim? scrim;

  _AnchoredContextMenuDelegate({
    required this.anchorRect,
    required this.pointerPosition,
    required this.alignEnd,
    required this.screenPadding,
    required this.hasReactionBar,
    required this.scrim,
    super.anchor,
  }) : super(repaint: scrim?.opacity);

  Rect get _currentAnchorRect => anchor?.rect ?? anchorRect;

  /// The rect the menu is placed around: the anchor in touch mode, or the
  /// pointer moved along with the anchor in pointer mode.
  Rect get _placementRect {
    final pointer = pointerPosition;
    if (pointer == null) {
      return _currentAnchorRect;
    }
    final shifted = pointer + (anchor?.shift ?? Offset.zero);
    return Rect.fromLTWH(shifted.dx, shifted.dy, 0, 0);
  }

  @override
  BoxConstraints constraintsForChild(
    int index,
    Size size,
    List<Size> previousSizes,
  ) {
    final bounds = screenPadding.deflateRect(Offset.zero & size);
    final maxWidth = math.max(0.0, bounds.width);
    final isReactionBar = hasReactionBar && index == 0;
    if (isReactionBar) {
      return BoxConstraints(maxWidth: maxWidth);
    }
    final reservedHeight = hasReactionBar
        ? previousSizes.first.height + AnchoredContextMenuLayout.gap
        : 0.0;
    return BoxConstraints(
      maxWidth: maxWidth,
      maxHeight: math.max(0.0, bounds.height - reservedHeight),
    );
  }

  @override
  List<Offset> positionChildren(Size size, List<Size> childSizes) {
    final layout = AnchoredContextMenuLayout.compute(
      bounds: screenPadding.deflateRect(Offset.zero & size),
      anchor: _placementRect,
      menuSize: childSizes.last,
      reactionSize: hasReactionBar ? childSizes.first : null,
      alignEnd: alignEnd,
      followPointer: pointerPosition != null,
    );
    return [?layout.reactionOffset, layout.menuOffset];
  }

  @override
  void paintBehind(Canvas canvas, Size size) {
    final scrim = this.scrim;
    if (scrim == null || scrim.opacity.value == 0) {
      return;
    }
    final hole = RRect.fromRectAndRadius(_currentAnchorRect, scrim.radius);
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(hole);
    final color = scrim.color;
    canvas.drawPath(
      path,
      Paint()..color = color.withValues(alpha: color.a * scrim.opacity.value),
    );
  }

  @override
  bool shouldRelayout(_AnchoredContextMenuDelegate oldDelegate) {
    return anchorRect != oldDelegate.anchorRect ||
        pointerPosition != oldDelegate.pointerPosition ||
        alignEnd != oldDelegate.alignEnd ||
        screenPadding != oldDelegate.screenPadding ||
        hasReactionBar != oldDelegate.hasReactionBar ||
        anchor != oldDelegate.anchor;
  }
}

class _ReactionPill extends StatelessWidget {
  final Widget child;

  const _ReactionPill({required this.child});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Material(
      color: colorScheme.surfaceContainerHigh,
      elevation: 3,
      shadowColor: colorScheme.shadow,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: child,
      ),
    );
  }
}

/// The action list. Selecting "more" swaps the rows for [moreActions] in
/// place, which keeps the footprint small and works the same for touch,
/// pointer and keyboard.
class _ActionMenu<T> extends StatefulWidget {
  static const minWidth = 200.0;
  static const maxWidth = 240.0;

  final List<AnchoredMenuAction<T>> actions;
  final List<AnchoredMenuAction<T>> moreActions;
  final String moreLabel;
  final bool dense;

  const _ActionMenu({
    required this.actions,
    required this.moreActions,
    required this.moreLabel,
    required this.dense,
  });

  @override
  State<_ActionMenu<T>> createState() => _ActionMenuState<T>();
}

class _ActionMenuState<T> extends State<_ActionMenu<T>> {
  final _menuFocusNode = FocusNode(debugLabel: 'AnchoredContextMenu');
  final _firstRowFocusNode = FocusNode(debugLabel: 'AnchoredContextMenu row');
  bool _showingMore = false;

  @override
  void dispose() {
    _menuFocusNode.dispose();
    _firstRowFocusNode.dispose();
    super.dispose();
  }

  void _setShowingMore(bool value) {
    setState(() => _showingMore = value);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _firstRowFocusNode.requestFocus();
      }
    });
  }

  // The menu opens without a focused row so a pointer user sees no stray
  // highlight; the first arrow press then enters the rows.
  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final focused = FocusManager.instance.primaryFocus;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      if (focused == _menuFocusNode) {
        _firstRowFocusNode.requestFocus();
      } else {
        focused?.nextFocus();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      focused?.previousFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft && _showingMore) {
      _setShowingMore(false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final rows = _showingMore ? _moreRows(context) : _mainRows();

    return Focus(
      focusNode: _menuFocusNode,
      autofocus: true,
      skipTraversal: true,
      onKeyEvent: _handleKey,
      child: Material(
        color: colorScheme.surfaceContainer,
        elevation: 3,
        shadowColor: colorScheme.shadow,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: _ActionMenu.minWidth,
            maxWidth: _ActionMenu.maxWidth,
          ),
          child: IntrinsicWidth(
            child: AnimatedSize(
              duration: const Duration(milliseconds: 140),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  key: ValueKey(_showingMore),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: rows,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _mainRows() {
    return [
      for (final (index, action) in widget.actions.indexed)
        _actionRow(action, focusNode: index == 0 ? _firstRowFocusNode : null),
      if (widget.moreActions.isNotEmpty)
        _MenuRow(
          icon: Icons.more_horiz_rounded,
          label: widget.moreLabel,
          trailing: Icons.chevron_right_rounded,
          dense: widget.dense,
          focusNode: widget.actions.isEmpty ? _firstRowFocusNode : null,
          onTap: () => _setShowingMore(true),
        ),
    ];
  }

  List<Widget> _moreRows(BuildContext context) {
    return [
      _MenuRow(
        icon: Icons.arrow_back_rounded,
        label: MaterialLocalizations.of(context).backButtonTooltip,
        dense: widget.dense,
        focusNode: _firstRowFocusNode,
        onTap: () => _setShowingMore(false),
      ),
      const Divider(height: 9, indent: 12, endIndent: 12),
      for (final action in widget.moreActions) _actionRow(action),
    ];
  }

  Widget _actionRow(AnchoredMenuAction<T> action, {FocusNode? focusNode}) {
    return _MenuRow(
      icon: action.icon,
      label: action.label,
      destructive: action.destructive,
      dense: widget.dense,
      focusNode: focusNode,
      onTap: () => Navigator.of(context).pop(action.value),
    );
  }
}

class _MenuRow extends StatelessWidget {
  static const _touchHeight = 44.0;
  static const _denseHeight = 36.0;

  final IconData icon;
  final String label;
  final IconData? trailing;
  final bool destructive;
  final bool dense;
  final FocusNode? focusNode;
  final VoidCallback onTap;

  const _MenuRow({
    required this.icon,
    required this.label,
    required this.dense,
    required this.onTap,
    this.trailing,
    this.destructive = false,
    this.focusNode,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = destructive ? colorScheme.error : colorScheme.onSurface;
    final iconColor = destructive
        ? colorScheme.error
        : colorScheme.onSurfaceVariant;
    final textStyle = theme.textTheme.bodyMedium?.copyWith(color: foreground);

    return InkWell(
      focusNode: focusNode,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: dense ? _denseHeight : _touchHeight,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Icon(icon, size: 20, color: iconColor),
              const SizedBox(width: 12),
              Expanded(child: Text(label, style: textStyle)),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                Icon(trailing, size: 20, color: colorScheme.onSurfaceVariant),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
