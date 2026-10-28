part of 'chat_room_page.dart';

/// Wraps a message row so that, in selection mode, tapping anywhere on the row
/// toggles it, a check indicator appears at the leading edge and selected rows
/// get a tonal highlight.
///
/// The tree shape is the same in and out of selection mode, and the shift that
/// makes room for the indicator is paint-only, so entering selection mode
/// neither remounts bubbles (audio players, images) nor invalidates the
/// message list's measured row extents.
class _SelectableMessageRow extends StatelessWidget {
  static const double _indicatorSlotWidth = 40;

  final ChatMessage message;
  final MessageSelectionController selection;
  final Widget child;

  const _SelectableMessageRow({
    super.key,
    required this.message,
    required this.selection,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: selection,
      builder: (context, child) {
        final isActive = selection.isActive;
        final isSelected = selection.isSelected(message.id);
        return _buildRow(context, isActive, isSelected, child!);
      },
      child: child,
    );
  }

  Widget _buildRow(
    BuildContext context,
    bool isActive,
    bool isSelected,
    Widget child,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final direction = Directionality.of(context) == TextDirection.rtl ? -1 : 1;
    // Outgoing bubbles sit at the trailing edge and leave the leading space
    // free; incoming ones start there, so they slide over to make room.
    final shift = message.isMe ? 0.0 : _indicatorSlotWidth * direction;

    return Semantics(
      checked: isActive ? isSelected : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: isActive ? () => selection.toggle(message) : null,
        onLongPress: isActive ? () => selection.toggle(message) : null,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              left: -8,
              right: -8,
              top: 1,
              bottom: -1,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                decoration: BoxDecoration(
                  color: isSelected
                      ? colorScheme.secondaryContainer.withValues(alpha: 0.7)
                      : colorScheme.secondaryContainer.withValues(alpha: 0),
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            ),
            TweenAnimationBuilder<double>(
              tween: Tween(end: isActive ? 1 : 0),
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              builder: (context, progress, child) => Transform.translate(
                offset: Offset(shift * progress, 0),
                child: child,
              ),
              child: AbsorbPointer(absorbing: isActive, child: child),
            ),
            PositionedDirectional(
              start: 4,
              top: 0,
              bottom: 0,
              child: Center(
                child: AnimatedScale(
                  scale: isActive ? 1 : 0,
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOutBack,
                  child: _SelectionCheck(isSelected: isSelected),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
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
      duration: const Duration(milliseconds: 160),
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
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutBack,
        child: Icon(Icons.check, size: 16, color: colorScheme.onPrimary),
      ),
    );
  }
}

/// Contextual top app bar that replaces the room header while messages are
/// selected.
class _SelectionHeader extends StatelessWidget {
  final MessageSelectionController selection;
  final VoidCallback onClose;
  final VoidCallback onCopy;
  final VoidCallback onForward;
  final VoidCallback onDelete;

  const _SelectionHeader({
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
                tooltip: 'Exit selection',
                onPressed: onClose,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 150),
                  layoutBuilder: (current, previous) => Stack(
                    alignment: AlignmentDirectional.centerStart,
                    children: [...previous, ?current],
                  ),
                  child: Text(
                    '$count selected',
                    key: ValueKey(count),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
              ),
              if (selection.hasText)
                IconButton(
                  icon: const Icon(Icons.copy_outlined),
                  tooltip: 'Copy text',
                  onPressed: onCopy,
                ),
              IconButton(
                icon: const Icon(Icons.forward_outlined),
                tooltip: selection.canForwardAll
                    ? 'Forward'
                    : "Some selected messages can't be forwarded",
                onPressed: selection.canForwardAll ? onForward : null,
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: selection.canDeleteAll
                    ? 'Delete'
                    : "You can't delete some selected messages",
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
  required Widget child,
}) {
  return _SelectableMessageRow(
    message: message,
    selection: selection,
    child: child,
  );
}
