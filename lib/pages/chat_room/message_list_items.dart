part of 'chat_room_page.dart';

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
    final labelStyle = _scaledChatTextStyleOrNull(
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
class _TimelineUnavailable extends StatelessWidget {
  final VoidCallback onRetry;

  const _TimelineUnavailable({required this.onRetry});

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
  return _TimelineUnavailable(onRetry: onRetry);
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
        child: ChatBackgroundLabelBackdrop(
          child: _MessageText(
            text: message.displayBody(context.l10n),
            style: textStyle,
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}

class _TypingIndicator extends StatelessWidget {
  final List<String> typingUsers;
  final double chatFontScale;

  const _TypingIndicator({
    required this.typingUsers,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final text = _formatTypingText(context.l10n, typingUsers);
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      alignment: Alignment.centerLeft,
      constraints: const BoxConstraints(minHeight: 36),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: text == null
          ? const SizedBox.shrink()
          : ChatBackgroundLabelBackdrop(
              child: Text(
                text,
                style: _scaledChatTextStyleOrNull(
                  Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                  chatFontScale,
                ),
              ),
            ),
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

class _MessageTextStyles {
  final TextStyle outgoingBodyStyle;
  final TextStyle incomingBodyStyle;
  final TextStyle senderStyle;
  final TextStyle systemStyle;
  final TextStyle daySeparatorStyle;

  /// Uncolored base style for bubble footers; the bubble tints it to match
  /// its own foreground.
  final TextStyle timestampStyle;

  const _MessageTextStyles({
    required this.outgoingBodyStyle,
    required this.incomingBodyStyle,
    required this.senderStyle,
    required this.systemStyle,
    required this.daySeparatorStyle,
    required this.timestampStyle,
  });

  static TextStyle timestampStyleFor(
    TextTheme textTheme,
    double chatFontScale,
  ) {
    return _scaledChatTextStyle(
      textTheme.labelSmall ?? const TextStyle(),
      chatFontScale,
    ).copyWith(height: 1.2, letterSpacing: 0);
  }

  static TextStyle daySeparatorStyleFor(
    TextTheme textTheme,
    ColorScheme colorScheme,
    double chatFontScale,
  ) {
    return _scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    ).copyWith(color: colorScheme.onSurfaceVariant, height: 1.2);
  }

  factory _MessageTextStyles.fromContext(
    BuildContext context,
    double chatFontScale,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final bodyBaseStyle = _scaledChatTextStyle(
      textTheme.bodyMedium ?? const TextStyle(),
      chatFontScale,
    );
    final senderBaseStyle = _scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    );

    return _MessageTextStyles(
      outgoingBodyStyle: bodyBaseStyle.copyWith(
        color: colorScheme.onPrimary,
        height: 1.3,
      ),
      incomingBodyStyle: bodyBaseStyle.copyWith(
        color: colorScheme.onSurface,
        height: 1.3,
      ),
      senderStyle: senderBaseStyle.copyWith(
        color: colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w600,
      ),
      systemStyle:
          _scaledChatTextStyle(
            textTheme.bodySmall ?? const TextStyle(),
            chatFontScale,
          ).copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w500,
            height: 1.35,
            fontStyle: FontStyle.normal,
          ),
      daySeparatorStyle: daySeparatorStyleFor(
        textTheme,
        colorScheme,
        chatFontScale,
      ),
      timestampStyle: timestampStyleFor(textTheme, chatFontScale),
    );
  }
}
