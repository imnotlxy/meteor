part of 'message_list.dart';

/// Wraps a message row so that, in selection mode, tapping anywhere on the row
/// toggles it, a check indicator appears at the leading edge and selected rows
/// get a tonal highlight. Highlights of directly adjacent selected rows merge
/// into one block with rounded corners only at its outer ends.
///
/// A message the user jumped to flashes underneath the selection highlight,
/// so a selected row keeps its selected look throughout.
///
/// The tree shape is the same in and out of selection mode, and the shift that
/// makes room for the indicator is paint-only, so entering selection mode
/// neither remounts bubbles (audio players, images) nor invalidates the
/// message list's measured row extents.
///
/// In selection mode a row also takes the keyboard focus in place of what is
/// inside it, and Space or Enter toggle it.
class _SelectableMessageRow extends StatefulWidget {
  final ChatMessage message;
  final MessageSelectionController selection;
  final _JumpHighlightController? jumpHighlight;

  /// Ids of the rows directly above and below whose highlight may merge with
  /// this one; null when a day separator, system event or list end is there.
  final String? previousRowMessageId;
  final String? nextRowMessageId;

  /// The rows this one is among, which a range is selected from; null when
  /// it stands alone.
  final _SelectableRows? rows;
  final Widget child;

  const _SelectableMessageRow({
    super.key,
    required this.message,
    required this.selection,
    this.jumpHighlight,
    this.previousRowMessageId,
    this.nextRowMessageId,
    this.rows,
    required this.child,
  });

  @override
  State<_SelectableMessageRow> createState() => _SelectableMessageRowState();
}

class _SelectableMessageRowState extends State<_SelectableMessageRow> {
  static const double _indicatorSlotWidth = 40;

  bool _showFocusHighlight = false;

  late final Map<Type, Action<Intent>> _toggleActions = {
    ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => _toggle()),
    ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
      onInvoke: (_) => _toggle(),
    ),
  };

  void _toggle() => widget.selection.toggle(widget.message);

  /// With Shift held, a click selects everything from the message picked
  /// before up to this one, as in a list of files.
  void _handleTap() {
    final rows = widget.rows;
    if (rows != null && HardwareKeyboard.instance.isShiftPressed) {
      widget.selection.extendRangeTo(widget.message, rows.messages);
    } else {
      _toggle();
    }
  }

  void _onShowFocusHighlight(bool showFocusHighlight) {
    setState(() => _showFocusHighlight = showFocusHighlight);
  }

  bool _isSelected(String? messageId) =>
      messageId != null && widget.selection.isSelected(messageId);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.selection,
      builder: (context, child) {
        final isSelected = widget.selection.isSelected(widget.message.id);
        return _buildRow(
          context,
          isActive: widget.selection.isActive,
          isSelected: isSelected,
          joinsPrevious: isSelected && _isSelected(widget.previousRowMessageId),
          joinsNext: isSelected && _isSelected(widget.nextRowMessageId),
          child: child!,
        );
      },
      child: widget.child,
    );
  }

  Widget _buildRow(
    BuildContext context, {
    required bool isActive,
    required bool isSelected,
    required bool joinsPrevious,
    required bool joinsNext,
    required Widget child,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final direction = Directionality.of(context) == TextDirection.rtl ? -1 : 1;
    // Outgoing bubbles sit at the trailing edge and leave the leading space
    // free; incoming ones start there, so they slide over to make room.
    final shift = widget.message.isMe ? 0.0 : _indicatorSlotWidth * direction;
    // Opaque so that merged highlights can overlap at their shared edge
    // without a darker or anti-aliased seam showing where rows meet.
    final highlightColor = Color.alphaBlend(
      colorScheme.secondaryContainer.withValues(alpha: 0.7),
      colorScheme.surface,
    );

    return Semantics(
      checked: isActive ? isSelected : null,
      child: FocusableActionDetector(
        enabled:
            isActive && MessageSelectionController.isSelectable(widget.message),
        actions: _toggleActions,
        onShowFocusHighlight: _onShowFocusHighlight,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: isActive ? _handleTap : null,
          // Among other rows, a long press belongs to
          // [_RangeSelectionGestures], which lets it go on as a drag.
          onLongPress: isActive && widget.rows == null ? _toggle : null,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              if (widget.jumpHighlight case final jumpHighlight?)
                Positioned.fill(
                  left: -8,
                  right: -8,
                  top: 1,
                  bottom: -1,
                  child: _JumpHighlightBackground(
                    controller: jumpHighlight,
                    messageId: widget.message.id,
                  ),
                ),
              Positioned.fill(
                left: -8,
                right: -8,
                top: joinsPrevious ? 0 : 1,
                bottom: -1,
                child: AnimatedContainer(
                  duration: Motion.of(context).short3,
                  curve: Motion.inPlace,
                  decoration: BoxDecoration(
                    color: isSelected
                        ? highlightColor
                        : highlightColor.withValues(alpha: 0),
                    border: _showFocusHighlight
                        ? Border.all(color: colorScheme.primary, width: 2)
                        : null,
                    borderRadius: selectionHighlightRadius(
                      joinsPrevious: joinsPrevious,
                      joinsNext: joinsNext,
                    ),
                  ),
                ),
              ),
              TweenAnimationBuilder<double>(
                tween: Tween(end: isActive ? 1 : 0),
                duration: Motion.of(context).short4,
                curve: Motion.inPlace,
                builder: (context, progress, child) => Transform.translate(
                  offset: Offset(shift * progress, 0),
                  child: child,
                ),
                child: AbsorbPointer(
                  absorbing: isActive,
                  child: ExcludeFocus(excluding: isActive, child: child),
                ),
              ),
              PositionedDirectional(
                start: 4,
                top: 0,
                bottom: 0,
                child: Center(
                  child: AnimatedScale(
                    scale: isActive ? 1 : 0,
                    duration: Motion.of(context).short4,
                    curve: Curves.easeOutBack,
                    child: _SelectionCheck(isSelected: isSelected),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Corner radii of a selected row's highlight. Within a run of adjacent
/// selected rows only the top of the first and the bottom of the last are
/// rounded, so the run reads as a single block. Rows only stack vertically,
/// so the result is the same for either text direction.
@visibleForTesting
BorderRadius selectionHighlightRadius({
  required bool joinsPrevious,
  required bool joinsNext,
}) {
  const rounded = Radius.circular(16);
  return BorderRadius.vertical(
    top: joinsPrevious ? Radius.zero : rounded,
    bottom: joinsNext ? Radius.zero : rounded,
  );
}

/// M3 style round check: an outlined ring that fills with the primary color
/// and pops a check mark when selected.
class _SelectionCheck extends StatelessWidget {
  final bool isSelected;

  const _SelectionCheck({required this.isSelected});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: Motion.of(context).short3,
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: isSelected ? colorScheme.primary : colorScheme.surface,
        border: Border.all(
          color: isSelected ? colorScheme.primary : colorScheme.outline,
          width: 2,
        ),
      ),
      child: AnimatedScale(
        scale: isSelected ? 1 : 0,
        duration: Motion.of(context).short3,
        curve: Curves.easeOutBack,
        child: Icon(Icons.check, size: 16, color: colorScheme.onPrimary),
      ),
    );
  }
}

/// Contextual top app bar that replaces the room header while messages are
/// selected.
class SelectionHeader extends StatelessWidget {
  final MessageSelectionController selection;
  final VoidCallback onClose;
  final VoidCallback onCopy;
  final VoidCallback onForward;
  final VoidCallback onDelete;

  const SelectionHeader({
    super.key,
    required this.selection,
    required this.onClose,
    required this.onCopy,
    required this.onForward,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final count = selection.count;
    final l10n = context.l10n;

    return Material(
      color: colorScheme.surfaceContainer,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: kToolbarHeight,
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.close),
                tooltip: l10n.selectionExit,
                onPressed: onClose,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: AnimatedSwitcher(
                  duration: Motion.of(context).short3,
                  layoutBuilder: (current, previous) => Stack(
                    alignment: AlignmentDirectional.centerStart,
                    children: [...previous, ?current],
                  ),
                  child: Text(
                    l10n.selectionCount(count),
                    key: ValueKey(count),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
              ),
              if (selection.hasText)
                IconButton(
                  icon: const Icon(Icons.copy_outlined),
                  tooltip: l10n.selectionCopyText,
                  onPressed: onCopy,
                ),
              IconButton(
                icon: const Icon(Icons.forward_outlined),
                tooltip: selection.canForwardAll
                    ? l10n.selectionForward
                    : l10n.selectionCannotForward,
                onPressed: selection.canForwardAll ? onForward : null,
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: selection.canDeleteAll
                    ? l10n.delete
                    : l10n.selectionCannotDelete,
                onPressed: selection.canDeleteAll ? onDelete : null,
              ),
              const SizedBox(width: 4),
            ],
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
Widget selectableMessageRowForTesting({
  required ChatMessage message,
  required MessageSelectionController selection,
  String? previousRowMessageId,
  String? nextRowMessageId,
  required Widget child,
}) {
  return _SelectableMessageRow(
    message: message,
    selection: selection,
    previousRowMessageId: previousRowMessageId,
    nextRowMessageId: nextRowMessageId,
    child: child,
  );
}
