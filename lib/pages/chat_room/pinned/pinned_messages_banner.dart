part of 'pinned_messages_page.dart';

/// Which pinned message the chat banner shows, as an index into the pins
/// ordered newest first.
///
/// Survives pinned-list updates from sync: a newly pinned message is selected
/// so the user sees it, otherwise the selected pin stays selected wherever it
/// moved, and when it was unpinned the selection keeps its position.
@immutable
class PinnedBannerSelection {
  static const PinnedBannerSelection empty = PinnedBannerSelection._([], 0);

  /// Newest pin first.
  final List<String> eventIds;
  final int index;

  const PinnedBannerSelection._(this.eventIds, this.index);

  factory PinnedBannerSelection.initial(List<String> newestFirstEventIds) =>
      PinnedBannerSelection._(List.unmodifiable(newestFirstEventIds), 0);

  bool get isEmpty => eventIds.isEmpty;

  String? get selectedEventId => isEmpty ? null : eventIds[index];

  /// 1-based, e.g. 1 for the newest pin.
  int get position => index + 1;

  PinnedBannerSelection select(int index) => isEmpty
      ? this
      : PinnedBannerSelection._(eventIds, index.clamp(0, eventIds.length - 1));

  /// Cycles towards older pins and wraps around to the newest.
  PinnedBannerSelection next() => isEmpty
      ? this
      : PinnedBannerSelection._(eventIds, (index + 1) % eventIds.length);

  PinnedBannerSelection update(List<String> newestFirstEventIds) {
    final eventIds = List<String>.unmodifiable(newestFirstEventIds);
    if (eventIds.isEmpty) {
      return empty;
    }
    final previous = this.eventIds.toSet();
    final addedIndex = eventIds.indexWhere((id) => !previous.contains(id));
    if (addedIndex >= 0 && previous.isNotEmpty) {
      return PinnedBannerSelection._(eventIds, addedIndex);
    }
    final selectedIndex = eventIds.indexOf(selectedEventId ?? '');
    if (selectedIndex >= 0) {
      return PinnedBannerSelection._(eventIds, selectedIndex);
    }
    return PinnedBannerSelection._(
      eventIds,
      index.clamp(0, eventIds.length - 1),
    );
  }
}

/// Element-style strip under the chat header with the selected pin, its
/// position among all pins, and an entry to the pinned messages page.
class PinnedMessagesBanner extends StatelessWidget {
  final String roomId;
  final PinnedMessages pinnedMessages;
  final PinnedBannerSelection selection;
  final VoidCallback onTap;
  final VoidCallback onViewAll;

  const PinnedMessagesBanner({
    super.key,
    required this.roomId,
    required this.pinnedMessages,
    required this.selection,
    required this.onTap,
    required this.onViewAll,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectedEventId = selection.selectedEventId;
    final pinned = pinnedMessages.messages
        .where((pinned) => pinned.eventId == selectedEventId)
        .firstOrNull;
    if (pinned == null) {
      return const SizedBox.shrink();
    }
    final message = pinned.message;
    // Pins come from their own timeline, so a reveal in the chat cannot be
    // matched to them; spoilers stay masked here.
    final imageSource = message?.previewImageSource(revealed: false);

    return Material(
      color: colorScheme.surfaceContainerLow,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 4, 6),
          child: Row(
            children: [
              _PinnedBannerIndicator(
                count: selection.eventIds.length,
                selectedIndex: selection.index,
              ),
              const SizedBox(width: 10),
              Icon(
                Icons.push_pin_outlined,
                size: 20,
                color: colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _PinnedBannerTicker(
                  selectedEventId: selectedEventId,
                  child: message != null && imageSource != null
                      ? _PinnedPicturePreview(
                          roomId: roomId,
                          message: message,
                          imageSource: imageSource,
                          extent: 32,
                          gap: 10,
                          fallbackText: pinnedMessages.previewTextOf(
                            pinned,
                            context.l10n,
                          ),
                          textBuilder: (text) => _PinnedBannerText(
                            selection: selection,
                            preview: text == null
                                ? message.senderName
                                : context.l10n.chatRoomSenderPreview(
                                    message.senderName,
                                    text,
                                  ),
                          ),
                        )
                      : _PinnedBannerText(
                          selection: selection,
                          preview: _bannerPreview(context.l10n, pinned),
                        ),
                ),
              ),
              TextButton(
                onPressed: onViewAll,
                child: Text(context.l10n.pinnedViewAll),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _bannerPreview(AppLocalizations l10n, PinnedMessage pinned) {
    final preview = pinnedMessages.previewTextOf(pinned, l10n);
    final message = pinned.message;
    return message == null
        ? preview
        : l10n.chatRoomSenderPreview(message.senderName, preview);
  }
}

/// Cross-fades the banner's text to that of another pin, which rises into
/// place as the one before rises away, like the next line of a ticker.
class _PinnedBannerTicker extends StatelessWidget {
  /// How far a line rises as it comes or goes.
  static const double _rise = 8;

  final String? selectedEventId;
  final Widget child;

  const _PinnedBannerTicker({
    required this.selectedEventId,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final currentKey = ValueKey(selectedEventId);
    // Unmounting the switcher ends a roll already under way, which a zero
    // duration would leave running.
    if (Motion.of(context).isReduced) {
      return ClipRect(
        child: KeyedSubtree(key: currentKey, child: child),
      );
    }
    return ClipRect(
      child: AnimatedSwitcher(
        duration: Motion.of(context).short3,
        switchInCurve: Motion.inPlace,
        switchOutCurve: Motion.inPlace,
        layoutBuilder: (current, previous) => Stack(
          alignment: AlignmentDirectional.centerStart,
          children: [...previous, ?current],
        ),
        transitionBuilder: (child, animation) {
          // A line that goes runs its animation backwards, from 1 to 0.
          final rise = child.key == currentKey ? _rise : -_rise;
          return FadeTransition(
            opacity: animation,
            child: AnimatedBuilder(
              animation: animation,
              builder: (context, child) => Transform.translate(
                offset: Offset(0, rise * (1 - animation.value)),
                child: child,
              ),
              child: child,
            ),
          );
        },
        child: KeyedSubtree(key: currentKey, child: child),
      ),
    );
  }
}

/// The banner's position line above the selected pin's preview.
class _PinnedBannerText extends StatelessWidget {
  final PinnedBannerSelection selection;
  final String preview;

  const _PinnedBannerText({required this.selection, required this.preview});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          context.l10n.pinnedBannerTitle(
            selection.position,
            selection.eventIds.length,
          ),
          style: textTheme.labelMedium?.copyWith(color: colorScheme.primary),
        ),
        Text(
          preview,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodyMedium?.copyWith(color: colorScheme.onSurface),
        ),
      ],
    );
  }
}

/// Vertical segments, one per pin (at most a few), highlighting the selected
/// one like Element's banner.
class _PinnedBannerIndicator extends StatelessWidget {
  static const int _maxSegments = 3;
  static const double _height = 32;

  final int count;
  final int selectedIndex;

  const _PinnedBannerIndicator({
    required this.count,
    required this.selectedIndex,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final segmentCount = math.min(count, _maxSegments);
    final selectedSegment = count <= _maxSegments
        ? selectedIndex
        : selectedIndex % _maxSegments;
    const gap = 2.0;
    final segmentHeight =
        (_height - gap * (segmentCount - 1)) / math.max(segmentCount, 1);
    final step = segmentHeight + gap;

    return SizedBox(
      width: 2,
      height: step * segmentCount - gap,
      child: Stack(
        children: [
          for (var segment = 0; segment < segmentCount; segment++)
            Positioned(
              top: step * segment,
              height: segmentHeight,
              left: 0,
              right: 0,
              child: _segment(colorScheme.outlineVariant),
            ),
          // The highlight slides over to the segment of the next pin; a
          // plain Positioned ends a slide under way once motion is reduced.
          if (Motion.of(context).isReduced)
            Positioned(
              key: const ValueKey('selected-pin-segment'),
              top: step * selectedSegment,
              height: segmentHeight,
              left: 0,
              right: 0,
              child: _segment(colorScheme.primary),
            )
          else
            AnimatedPositioned(
              key: const ValueKey('selected-pin-segment'),
              duration: Motion.of(context).short3,
              curve: Motion.inPlace,
              top: step * selectedSegment,
              height: segmentHeight,
              left: 0,
              right: 0,
              child: _segment(colorScheme.primary),
            ),
        ],
      ),
    );
  }

  Widget _segment(Color color) => DecoratedBox(
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(1),
    ),
  );
}
