part of 'chat_room_page.dart';

class _PollMessageContent extends StatelessWidget {
  final ChatMessage message;
  final double chatFontScale;

  /// Null while the poll cannot take votes yet, such as a local echo.
  final ValueChanged<String>? onVote;
  final VoidCallback onEndPoll;

  const _PollMessageContent({
    required this.message,
    required this.chatFontScale,
    required this.onVote,
    required this.onEndPoll,
  });

  VoidCallback? _voteHandler(ChatPoll poll, ChatPollAnswer answer) {
    final onVote = this.onVote;
    if (poll.isClosed || onVote == null) {
      return null;
    }
    return () {
      unawaited(HapticFeedback.selectionClick());
      onVote(answer.id);
    };
  }

  @override
  Widget build(BuildContext context) {
    final poll = message.poll;
    if (poll == null) {
      return const SizedBox.shrink();
    }

    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final totalVotes = poll.resultsVisible ? poll.totalVotes : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.poll_outlined,
              size: 18,
              color: message.isMe
                  ? colorScheme.onPrimary
                  : colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                poll.question,
                style: _scaledChatTextStyle(
                  textTheme.titleSmall?.copyWith(
                        color: message.isMe
                            ? colorScheme.onPrimary
                            : colorScheme.onSurface,
                        fontWeight: FontWeight.w700,
                      ) ??
                      TextStyle(
                        color: message.isMe
                            ? colorScheme.onPrimary
                            : colorScheme.onSurface,
                        fontWeight: FontWeight.w700,
                      ),
                  chatFontScale,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        for (final answer in poll.answers)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _PollAnswerButton(
              answer: answer,
              totalVotes: totalVotes,
              isOutgoing: message.isMe,
              chatFontScale: chatFontScale,
              resultsVisible: poll.resultsVisible,
              onTap: _voteHandler(poll, answer),
            ),
          ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text(
                _pollStatusText(context.l10n, poll),
                style: _scaledChatTextStyle(
                  textTheme.bodySmall?.copyWith(
                        color: message.isMe
                            ? colorScheme.onPrimary.withValues(alpha: 0.78)
                            : colorScheme.onSurfaceVariant,
                      ) ??
                      TextStyle(
                        color: message.isMe
                            ? colorScheme.onPrimary.withValues(alpha: 0.78)
                            : colorScheme.onSurfaceVariant,
                      ),
                  chatFontScale,
                ),
              ),
            ),
            if (message.isMe && !poll.isClosed) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: onEndPoll,
                style: TextButton.styleFrom(
                  foregroundColor: message.isMe
                      ? colorScheme.onPrimary
                      : colorScheme.primary,
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(context.l10n.messagePollEnd),
              ),
            ],
          ],
        ),
      ],
    );
  }

  String _pollStatusText(AppLocalizations l10n, ChatPoll poll) {
    final votes = l10n.messagePollVotes(poll.totalVotes);
    if (poll.isClosed) {
      return l10n.messagePollEnded(votes);
    }
    if (!poll.resultsVisible) {
      return l10n.messagePollResultsHidden;
    }
    return votes;
  }
}

class _PollAnswerButton extends StatelessWidget {
  final ChatPollAnswer answer;
  final int totalVotes;
  final bool isOutgoing;
  final bool resultsVisible;
  final double chatFontScale;
  final VoidCallback? onTap;

  const _PollAnswerButton({
    required this.answer,
    required this.totalVotes,
    required this.isOutgoing,
    required this.resultsVisible,
    required this.chatFontScale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final progress = !resultsVisible || totalVotes <= 0
        ? 0.0
        : answer.voteCount / totalVotes;
    final foregroundColor = isOutgoing
        ? colorScheme.onPrimary
        : colorScheme.onSurface;
    final borderColor = answer.isSelected
        ? (isOutgoing ? colorScheme.onPrimary : colorScheme.primary)
        : (isOutgoing
              ? colorScheme.onPrimary.withValues(alpha: 0.38)
              : colorScheme.outlineVariant);
    final fillColor = isOutgoing
        ? colorScheme.onPrimary.withValues(alpha: 0.18)
        : colorScheme.primaryContainer.withValues(alpha: 0.55);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 42),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: borderColor),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              Positioned.fill(
                child: FractionallySizedBox(
                  alignment: AlignmentDirectional.centerStart,
                  widthFactor: progress.clamp(0.0, 1.0),
                  child: ColoredBox(color: fillColor),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    Icon(
                      answer.isSelected
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      size: 18,
                      color: answer.isSelected
                          ? (isOutgoing
                                ? colorScheme.onPrimary
                                : colorScheme.primary)
                          : foregroundColor.withValues(alpha: 0.72),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        answer.text,
                        style: _scaledChatTextStyle(
                          textTheme.bodyMedium?.copyWith(
                                color: foregroundColor,
                              ) ??
                              TextStyle(color: foregroundColor),
                          chatFontScale,
                        ),
                      ),
                    ),
                    if (resultsVisible) ...[
                      const SizedBox(width: 8),
                      Text(
                        '${answer.voteCount}',
                        style: _scaledChatTextStyle(
                          textTheme.labelMedium?.copyWith(
                                color: foregroundColor.withValues(alpha: 0.82),
                                fontWeight: FontWeight.w700,
                              ) ??
                              TextStyle(
                                color: foregroundColor.withValues(alpha: 0.82),
                                fontWeight: FontWeight.w700,
                              ),
                          chatFontScale,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
Widget pollMessageContentForTesting({
  required ChatMessage message,
  required ValueChanged<String>? onVote,
}) => _PollMessageContent(
  message: message,
  chatFontScale: 1,
  onVote: onVote,
  onEndPoll: () {},
);
