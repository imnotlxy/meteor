part of 'chat_room_page.dart';

class _PollMessageContent extends StatelessWidget {
  final ChatMessage message;
  final double chatFontScale;

  /// Sends the user's whole choice. Null while the poll cannot take votes
  /// yet, such as a local echo.
  final ValueChanged<List<String>>? onVote;
  final VoidCallback onEndPoll;

  /// Lists who chose the answer with this id; null when nobody can be named,
  /// as while an undisclosed poll is open.
  final ValueChanged<String>? onShowVoters;

  const _PollMessageContent({
    required this.message,
    required this.chatFontScale,
    required this.onVote,
    required this.onEndPoll,
    this.onShowVoters,
  });

  /// Null when tapping [answer] can do nothing: the poll ended, cannot take
  /// votes yet, or the user already chose as many answers as allowed.
  VoidCallback? _voteHandler(ChatPoll poll, ChatPollAnswer answer) {
    final onVote = this.onVote;
    if (poll.isClosed || onVote == null) {
      return null;
    }
    final choice = poll.choiceAfterTapping(answer.id);
    if (choice == null) {
      return null;
    }
    return () {
      unawaited(HapticFeedback.selectionClick());
      onVote(choice);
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
    final totalVotes = poll.totalVotes ?? 0;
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
              isMultipleChoice: poll.isMultipleChoice,
              isAtLimit:
                  !poll.isClosed &&
                  onVote != null &&
                  poll.choiceAfterTapping(answer.id) == null,
              chatFontScale: chatFontScale,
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
            if (_showsVoters(poll)) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: () => onShowVoters?.call(_firstVotedAnswerId(poll)),
                style: TextButton.styleFrom(
                  foregroundColor: message.isMe
                      ? colorScheme.onPrimary
                      : colorScheme.primary,
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(context.l10n.messagePollShowVoters),
              ),
            ],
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

  bool _showsVoters(ChatPoll poll) =>
      onShowVoters != null &&
      poll.resultsVisible &&
      poll.answers.any((answer) => answer.voters.isNotEmpty);

  String _firstVotedAnswerId(ChatPoll poll) => poll.answers
      .firstWhere(
        (answer) => answer.voters.isNotEmpty,
        orElse: () => poll.answers.first,
      )
      .id;

  String _pollStatusText(AppLocalizations l10n, ChatPoll poll) {
    final totalVotes = poll.totalVotes;
    final status = totalVotes == null
        ? l10n.messagePollResultsHidden
        : l10n.messagePollVotes(totalVotes);
    if (poll.isClosed) {
      return l10n.messagePollEnded(status);
    }
    if (!poll.isMultipleChoice) {
      return status;
    }
    return l10n.messagePollStatusWithChoices(
      status,
      l10n.messagePollChooseUpTo(poll.maxSelections),
    );
  }
}

class _PollAnswerButton extends StatelessWidget {
  final ChatPollAnswer answer;
  final int totalVotes;
  final bool isOutgoing;

  /// Checkboxes instead of radio buttons.
  final bool isMultipleChoice;

  /// The user already chose as many other answers as allowed, so this one
  /// cannot be chosen until they drop one.
  final bool isAtLimit;
  final double chatFontScale;
  final VoidCallback? onTap;

  const _PollAnswerButton({
    required this.answer,
    required this.totalVotes,
    required this.isOutgoing,
    required this.isMultipleChoice,
    required this.isAtLimit,
    required this.chatFontScale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final voteCount = answer.voteCount;
    final progress = voteCount == null || totalVotes <= 0
        ? 0.0
        : voteCount / totalVotes;
    final baseForegroundColor = isOutgoing
        ? colorScheme.onPrimary
        : colorScheme.onSurface;
    final foregroundColor = isAtLimit
        ? baseForegroundColor.withValues(alpha: 0.5)
        : baseForegroundColor;
    final borderColor = answer.isSelected
        ? (isOutgoing ? colorScheme.onPrimary : colorScheme.primary)
        : (isOutgoing
              ? colorScheme.onPrimary.withValues(alpha: 0.38)
              : colorScheme.outlineVariant);
    final fillColor = isOutgoing
        ? colorScheme.onPrimary.withValues(alpha: 0.18)
        : colorScheme.primaryContainer.withValues(alpha: 0.55);

    return Semantics(
      container: true,
      checked: answer.isSelected,
      inMutuallyExclusiveGroup: !isMultipleChoice,
      enabled: onTap != null || answer.isSelected,
      label: voteCount == null
          ? answer.text
          : '${answer.text}, ${context.l10n.messagePollVotes(voteCount)}',
      excludeSemantics: true,
      onTap: onTap,
      child: Material(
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
                        switch ((isMultipleChoice, answer.isSelected)) {
                          (true, true) => Icons.check_box,
                          (true, false) => Icons.check_box_outline_blank,
                          (false, true) => Icons.radio_button_checked,
                          (false, false) => Icons.radio_button_unchecked,
                        },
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
                      if (voteCount != null) ...[
                        const SizedBox(width: 8),
                        Text(
                          '$voteCount',
                          style: _scaledChatTextStyle(
                            textTheme.labelMedium?.copyWith(
                                  color: foregroundColor.withValues(
                                    alpha: 0.82,
                                  ),
                                  fontWeight: FontWeight.w700,
                                ) ??
                                TextStyle(
                                  color: foregroundColor.withValues(
                                    alpha: 0.82,
                                  ),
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
      ),
    );
  }
}

/// Lists who chose each answer of [poll], one tab per answer, starting at
/// [initialAnswerId]. It follows [poll] while open and closes once the
/// voters can no longer be named, e.g. when the message is deleted.
Future<void> _showPollVoters(
  BuildContext context, {
  required String roomId,
  required ValueListenable<ChatPoll?> poll,
  required String initialAnswerId,
  required ValueChanged<String> onOpenProfile,
}) {
  final profiles = _MemberProfilesScope.of(context);
  return _showMemberListModal(
    context,
    ({required showsCloseButton}) => _PollVotersView(
      roomId: roomId,
      poll: poll,
      initialAnswerId: initialAnswerId,
      profiles: profiles,
      showsCloseButton: showsCloseButton,
      onOpenProfile: onOpenProfile,
    ),
  );
}

class _PollVotersView extends StatefulWidget {
  final String roomId;
  final ValueListenable<ChatPoll?> poll;
  final String initialAnswerId;
  final RoomMemberProfileStore? profiles;
  final bool showsCloseButton;
  final ValueChanged<String> onOpenProfile;

  const _PollVotersView({
    required this.roomId,
    required this.poll,
    required this.initialAnswerId,
    required this.profiles,
    required this.showsCloseButton,
    required this.onOpenProfile,
  });

  @override
  State<_PollVotersView> createState() => _PollVotersViewState();
}

class _PollVotersViewState extends State<_PollVotersView>
    with SingleTickerProviderStateMixin {
  /// A [ListTile] with a subtitle.
  static const double _tileHeight = 72;

  late ChatPoll? _poll = widget.poll.value;

  /// Answers only change by an edit, which a poll with voters does not take,
  /// so the tabs stay as they opened.
  late final TabController _tabs = TabController(
    length: _poll?.answers.length ?? 0,
    initialIndex: math.max(
      0,
      _poll?.answers.indexWhere(
            (answer) => answer.id == widget.initialAnswerId,
          ) ??
          0,
    ),
    vsync: this,
  );

  var _isClosing = false;

  @override
  void initState() {
    super.initState();
    widget.poll.addListener(_onPollChanged);
    widget.profiles?.addListener(_onProfilesChanged);
  }

  @override
  void dispose() {
    widget.poll.removeListener(_onPollChanged);
    widget.profiles?.removeListener(_onProfilesChanged);
    _tabs.dispose();
    super.dispose();
  }

  void _onProfilesChanged() {
    if (!_isClosing) {
      setState(() {});
    }
  }

  void _onPollChanged() {
    if (_isClosing) {
      return;
    }
    final poll = widget.poll.value;
    final shown = _poll;
    if (poll == null ||
        shown == null ||
        !poll.resultsVisible ||
        poll.answers.length != shown.answers.length) {
      _close();
      return;
    }
    setState(() => _poll = poll);
  }

  void _close() {
    _isClosing = true;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) {
      return;
    }
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  void _openProfile(String userId) {
    Navigator.of(context).pop();
    widget.onOpenProfile(userId);
  }

  @override
  Widget build(BuildContext context) {
    final poll = _poll;
    if (poll == null || poll.answers.isEmpty) {
      return const SizedBox.shrink();
    }
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(
            24,
            widget.showsCloseButton ? 16 : 0,
            12,
            4,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  poll.question,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleMedium,
                ),
              ),
              if (widget.showsCloseButton)
                IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
            ],
          ),
        ),
        TabBar(
          controller: _tabs,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          dividerColor: colorScheme.outlineVariant,
          tabs: [
            for (final answer in poll.answers)
              Semantics(
                label: l10n.messagePollVotersTab(
                  answer.text,
                  answer.voters.length,
                ),
                excludeSemantics: true,
                child: Tab(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 160),
                        child: Text(
                          answer.text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(answer.voters.length.toString()),
                    ],
                  ),
                ),
              ),
          ],
        ),
        Flexible(
          child: SizedBox(
            height: _listHeight(context, poll),
            child: TabBarView(
              controller: _tabs,
              children: [
                for (final answer in poll.answers)
                  answer.voters.isEmpty
                      ? Center(
                          child: Text(
                            l10n.messagePollNoVoters,
                            style: textTheme.bodyMedium?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        )
                      : _ReactionSendersList(
                          key: ValueKey(answer.id),
                          roomId: widget.roomId,
                          members: [
                            for (final voter in answer.voters)
                              (userId: voter.userId, isMe: voter.isMe),
                          ],
                          profiles: widget.profiles,
                          onOpenProfile: _openProfile,
                        ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Tall enough for the longest list, and for one row when nobody chose
  /// an answer; the surrounding sheet or dialog caps it.
  double _listHeight(BuildContext context, ChatPoll poll) {
    final longest = math.max(
      1,
      poll.answers.map((answer) => answer.voters.length).reduce(math.max),
    );
    return MediaQuery.textScalerOf(context).scale(_tileHeight) * longest +
        _ReactionSendersList.verticalPadding * 2;
  }
}

@visibleForTesting
Widget pollMessageContentForTesting({
  required ChatMessage message,
  required ValueChanged<List<String>>? onVote,
  ValueChanged<String>? onShowVoters,
}) => _PollMessageContent(
  message: message,
  chatFontScale: 1,
  onVote: onVote,
  onEndPoll: () {},
  onShowVoters: onShowVoters,
);

@visibleForTesting
Future<void> showPollVotersForTesting(
  BuildContext context, {
  required ValueListenable<ChatPoll?> poll,
  required String initialAnswerId,
}) => _showPollVoters(
  context,
  roomId: '!room:localhost',
  poll: poll,
  initialAnswerId: initialAnswerId,
  onOpenProfile: (_) {},
);
