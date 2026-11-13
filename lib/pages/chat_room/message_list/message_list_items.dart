part of 'message_list.dart';

String? _formatTypingText(AppLocalizations l10n, List<String> typingUsers) {
  return switch (typingUsers) {
    [] => null,
    [final name] => l10n.messageListTypingOne(name),
    [final first, final second] => l10n.messageListTypingTwo(first, second),
    [final first, final second, ...final others] => l10n.messageListTypingMany(
      others.length,
      first,
      second,
    ),
  };
}

/// The row above the oldest loaded message: a spinner while paginating, a
/// quiet retry prompt after a failure, or the start-of-history marker.
class _HistoryPaginationIndicator extends StatelessWidget {
  final bool isLoading;
  final bool hasFailed;
  final VoidCallback onRetry;
  final VoidCallback? onOpenPredecessor;
  final bool isThread;
  final double chatFontScale;

  const _HistoryPaginationIndicator({
    required this.isLoading,
    required this.hasFailed,
    required this.onRetry,
    this.onOpenPredecessor,
    required this.isThread,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final labelStyle = scaledChatTextStyleOrNull(
      Theme.of(context).textTheme.bodySmall?.copyWith(
        color: colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w500,
      ),
      chatFontScale,
    );

    if (hasFailed && !isLoading) {
      return SizedBox(
        height:
            _HistoryExtentEstimator._historyVerticalPadding +
            _HistoryExtentEstimator._historyRetryButtonExtent,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: ChatBackgroundLabelBackdrop(
                  child: Text(
                    '${context.l10n.messageListLoadEarlierFailed} ·',
                    style: labelStyle,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              TextButton(
                onPressed: onRetry,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 32),
                  textStyle: labelStyle,
                ),
                child: Text(context.l10n.retry),
              ),
            ],
          ),
        ),
      );
    }

    if (onOpenPredecessor case final onOpenPredecessor? when !isLoading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ChatBackgroundLabelBackdrop(
              child: Text(
                context.l10n.messageListPredecessorHint,
                style: labelStyle,
                textAlign: TextAlign.center,
              ),
            ),
            const SizedBox(
              height: _HistoryExtentEstimator._historyPredecessorButtonGap,
            ),
            TextButton.icon(
              onPressed: onOpenPredecessor,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(
                  0,
                  _HistoryExtentEstimator._historyRetryButtonExtent,
                ),
                textStyle: labelStyle,
              ),
              icon: const Icon(Icons.history, size: 18),
              label: Text(context.l10n.messageListOpenPredecessor),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: isLoading
            ? SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: colorScheme.primary,
                ),
              )
            : ChatBackgroundLabelBackdrop(
                child: Text(
                  isThread
                      ? context.l10n.messageListBeginningOfThread
                      : context.l10n.messageListBeginningOfRoom,
                  style: labelStyle,
                ),
              ),
      ),
    );
  }
}

@visibleForTesting
Widget historyPaginationIndicatorForTesting({
  required bool isLoading,
  required bool hasFailed,
  required VoidCallback onRetry,
}) {
  return _HistoryPaginationIndicator(
    isLoading: isLoading,
    hasFailed: hasFailed,
    onRetry: onRetry,
    isThread: false,
    chatFontScale: 1,
  );
}

/// Shown in place of the message list when the timeline could not be opened
/// and nothing is cached to fall back on.
class TimelineUnavailable extends StatelessWidget {
  final VoidCallback onRetry;

  const TimelineUnavailable({super.key, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ChatBackgroundLabelBackdrop(
              child: Text(
                context.l10n.chatRoomMessagesUnavailable,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: onRetry, child: Text(context.l10n.retry)),
          ],
        ),
      ),
    );
  }
}

@visibleForTesting
Widget timelineUnavailableForTesting({required VoidCallback onRetry}) {
  return TimelineUnavailable(onRetry: onRetry);
}

class _SystemTimelineEvent extends StatelessWidget {
  final ChatMessage message;
  final TextStyle textStyle;

  const _SystemTimelineEvent({required this.message, required this.textStyle});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      child: Center(
        child: MessageText(
          text: message.displayBody(context.l10n),
          style: textStyle,
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}

/// The line a run of deleted messages is folded into, which tells how many
/// there are and unfolds them when tapped. Unfolded, it stays above them to
/// fold them again.
class _DeletedRunLine extends StatelessWidget {
  static const EdgeInsets _margin = EdgeInsets.symmetric(
    horizontal: 18,
    vertical: 4,
  );
  static const EdgeInsets _padding = EdgeInsets.symmetric(
    horizontal: 10,
    vertical: 6,
  );

  /// As tall as the note of one deleted message, which it replaces.
  static final double verticalChrome = _margin.vertical + _padding.vertical;

  final DeletedRunHeader header;
  final TextStyle textStyle;
  final VoidCallback onToggle;

  const _DeletedRunLine({
    super.key,
    required this.header,
    required this.textStyle,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final fontSize = textStyle.fontSize ?? 14;
    return Padding(
      padding: _margin,
      child: Center(
        child: Semantics(
          button: true,
          expanded: header.isExpanded,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              customBorder: const StadiumBorder(),
              onTap: onToggle,
              child: Padding(
                padding: _padding,
                child: ChatBackgroundLabelBackdrop(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          header.label(context.l10n),
                          style: textStyle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 2),
                      AnimatedRotation(
                        turns: header.isExpanded ? 0.5 : 0,
                        duration: Motion.of(context).short3,
                        curve: Motion.inPlace,
                        child: Icon(
                          Icons.expand_more,
                          size: fontSize * 1.25,
                          color: textStyle.color,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The row below the newest message that tells who is typing: hopping dots
/// in an incoming bubble next to the names. It fades in and out, and keeps
/// the height of an empty row unless the names wrap, so the history does not
/// move when someone starts or stops typing.
class _TypingIndicator extends StatefulWidget {
  static const double topMargin = 10;
  static const double dotsBubbleHeight = 20;
  static const double _verticalPadding = 8;
  static const EdgeInsets padding = EdgeInsets.symmetric(
    horizontal: 16,
    vertical: _verticalPadding,
  );
  static const double minHeight = dotsBubbleHeight + _verticalPadding * 2;
  static const double dotsBubbleHorizontalPadding = 8;
  static const double dotsBubbleWidth =
      TypingDots.dotDiameter * TypingDots.dotCount +
      TypingDots.dotGap * (TypingDots.dotCount - 1) +
      dotsBubbleHorizontalPadding * 2;

  /// Wide enough that, over a background, the surface behind the names
  /// leaves the dots their own bubble.
  static const double dotsGap = ChatBackgroundLabelBackdrop.horizontalReach + 6;

  final List<String> typingUsers;
  final double chatFontScale;

  /// Whether any of the row is inside the viewport; the dots rest otherwise.
  final ValueListenable<bool> isOnScreen;

  const _TypingIndicator({
    required this.typingUsers,
    required this.chatFontScale,
    required this.isOnScreen,
  });

  @override
  State<_TypingIndicator> createState() => _TypingIndicatorState();
}

class _TypingIndicatorState extends State<_TypingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _presence = AnimationController(vsync: this)
    ..addStatusListener(_handlePresenceStatus);
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _presence,
    curve: Motion.enter,
    reverseCurve: Motion.exit,
  );

  /// Outlives the typing itself by the fade out.
  String? _shownText;
  late Motion _motion;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motion = Motion.of(context);
    _presence.duration = _motion.short4;
    _syncPresence();
  }

  @override
  void didUpdateWidget(_TypingIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPresence();
  }

  @override
  void dispose() {
    _presence.dispose();
    super.dispose();
  }

  void _syncPresence() {
    final text = _formatTypingText(context.l10n, widget.typingUsers);
    if (text != null) {
      _shownText = text;
      if (_motion.isReduced) {
        _presence.value = 1;
      } else {
        _presence.forward();
      }
    } else if (_shownText != null) {
      if (_motion.isReduced) {
        _shownText = null;
        _presence.value = 0;
      } else {
        _presence.reverse();
      }
    }
  }

  void _handlePresenceStatus(AnimationStatus status) {
    if (status.isDismissed && _shownText != null) {
      setState(() => _shownText = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = _shownText;
    final notice = Padding(
      padding: _TypingIndicator.padding,
      child: text == null
          // As high as one line of the notice, so that only names that wrap
          // change the height.
          ? const SizedBox(
              width: double.infinity,
              height: _TypingIndicator.dotsBubbleHeight,
            )
          : FadeTransition(opacity: _opacity, child: _buildNotice(text)),
    );
    return Container(
      alignment: Alignment.centerLeft,
      constraints: const BoxConstraints(minHeight: _TypingIndicator.minHeight),
      margin: const EdgeInsets.only(top: _TypingIndicator.topMargin),
      child: MotionAnimatedSize(
        duration: _motion.short4,
        alignment: Alignment.topLeft,
        child: notice,
      ),
    );
  }

  Widget _buildNotice(String text) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Row(
      children: [
        Container(
          width: _TypingIndicator.dotsBubbleWidth,
          height: _TypingIndicator.dotsBubbleHeight,
          alignment: Alignment.center,
          decoration: ShapeDecoration(
            color: colorScheme.surfaceContainerHigh,
            shape: const StadiumBorder(),
          ),
          child: ValueListenableBuilder<bool>(
            valueListenable: widget.isOnScreen,
            builder: (context, isOnScreen, dots) =>
                TickerMode(enabled: isOnScreen, child: dots!),
            child: TypingDots(color: colorScheme.onSurfaceVariant),
          ),
        ),
        const SizedBox(width: _TypingIndicator.dotsGap),
        Flexible(
          child: ChatBackgroundLabelBackdrop(
            child: Text(
              text,
              style: scaledChatTextStyleOrNull(
                theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
                widget.chatFontScale,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Marks where the unread messages start, above the oldest of them.
class _UnreadDivider extends StatelessWidget {
  static const double verticalPadding = 8;

  final TextStyle textStyle;

  const _UnreadDivider({required this.textStyle});

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    final line = Expanded(child: Divider(height: 1, color: color));
    return Padding(
      padding: const EdgeInsets.symmetric(
        vertical: verticalPadding,
        horizontal: 8,
      ),
      child: Row(
        children: [
          line,
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: ChatBackgroundLabelBackdrop(
              child: Text(
                context.l10n.messageListNewMessages,
                style: textStyle.copyWith(
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
              ),
            ),
          ),
          line,
        ],
      ),
    );
  }
}

/// Draws a centered day label between two hairlines above the first message
/// of each calendar day.
class _DaySeparator extends StatelessWidget {
  static const double verticalPadding = 24;
  static const double labelVerticalPadding = 4;

  final String label;
  final TextStyle textStyle;

  const _DaySeparator({required this.label, required this.textStyle});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(
        top: verticalPadding - 8,
        bottom: 8,
        left: 8,
        right: 8,
      ),
      child: Center(
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: colorScheme.surfaceContainerHigh,
            shape: const StadiumBorder(),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: labelVerticalPadding,
            ),
            child: Text(label, style: textStyle, maxLines: 1),
          ),
        ),
      ),
    );
  }
}
