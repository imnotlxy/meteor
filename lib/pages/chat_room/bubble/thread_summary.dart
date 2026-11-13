part of 'message_bubble.dart';

/// Shown under a thread root in the main timeline, on the bubble's side: a
/// tonal pill with the reply count, who replied last and when. Tapping it
/// opens the thread.
class ThreadSummaryPill extends StatelessWidget {
  static const double topGap = 4;
  static const double _verticalPadding = 6;
  static const double _iconSize = 16;
  static const double _avatarRadius = 8.5;

  /// A ring of the page's surface around the avatar, so an avatar without a
  /// picture stays visible when its tone is the pill's own.
  static const double _avatarRing = 1.5;

  final String roomId;
  final String rootEventId;
  final ChatThreadSummary summary;
  final double chatFontScale;
  final VoidCallback onTap;

  const ThreadSummaryPill({
    super.key,
    required this.roomId,
    required this.rootEventId,
    required this.summary,
    required this.chatFontScale,
    required this.onTap,
  });

  /// The style of the reply count, whose line sets the pill's height whenever
  /// it is taller than the icon and the avatar.
  static TextStyle? countStyleOf(TextTheme textTheme, double chatFontScale) =>
      scaledChatTextStyleOrNull(
        textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        chatFontScale,
      );

  /// The pill's height when a line of its reply count is [countLineHeight]
  /// tall.
  static double extentFor({
    required double chatFontScale,
    required double countLineHeight,
  }) =>
      2 * _verticalPadding * chatFontScale +
      math.max(countLineHeight, _minContentHeight(chatFontScale));

  static double _minContentHeight(double chatFontScale) =>
      math.max(_iconSize, 2 * (_avatarRadius + _avatarRing)) * chatFontScale;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final contentColor = colorScheme.onSecondaryContainer;
    final l10n = context.l10n;
    final replyCountLabel = summary.replyCountLabel(l10n);
    final scale = chatFontScale;

    return Semantics(
      button: true,
      label: l10n.threadOpenSemantics(replyCountLabel),
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: colorScheme.secondaryContainer,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              10 * scale,
              _verticalPadding * scale,
              12 * scale,
              _verticalPadding * scale,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: _minContentHeight(scale)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.forum_outlined,
                    size: _iconSize * scale,
                    color: contentColor,
                  ),
                  SizedBox(width: 6 * scale),
                  Flexible(
                    child: Text(
                      replyCountLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: countStyleOf(
                        theme.textTheme,
                        scale,
                      )?.copyWith(color: contentColor),
                    ),
                  ),
                  Flexible(
                    child: ThreadLatestReply(
                      roomId: roomId,
                      rootEventId: rootEventId,
                      summary: summary,
                      chatFontScale: scale,
                      avatarRadius: _avatarRadius,
                      avatarRing: _avatarRing,
                      color: contentColor,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Avatar of whoever replied last in the thread, and when. Falls back to
/// fetching the reply when the homeserver's summary did not include a usable
/// one.
class ThreadLatestReply extends StatelessWidget {
  /// Keyed by room, root and reply count so a new reply triggers a refetch,
  /// while rebuilds and list recycling reuse the finished request.
  static final Map<String, Future<ThreadEventPreview?>> _fetched = {};
  static final Map<String, ThreadEventPreview?> _resolved = {};

  static void clearCache() {
    _fetched.clear();
    _resolved.clear();
  }

  final String roomId;
  final String rootEventId;
  final ChatThreadSummary summary;
  final double chatFontScale;
  final double avatarRadius;
  final double avatarRing;
  final Color color;

  const ThreadLatestReply({
    super.key,
    required this.roomId,
    required this.rootEventId,
    required this.summary,
    required this.chatFontScale,
    required this.avatarRadius,
    required this.avatarRing,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final latestReply = summary.latestReply;
    if (latestReply != null) return _buildReply(context, latestReply);
    if (summary.replyCount == 0) return const SizedBox.shrink();

    final cacheKey = '$roomId|$rootEventId|${summary.replyCount}';
    return FutureBuilder<ThreadEventPreview?>(
      future: _fetched.putIfAbsent(cacheKey, () => _fetch(cacheKey)),
      initialData: _resolved[cacheKey],
      builder: (context, snapshot) {
        final reply = snapshot.data;
        return reply == null
            ? const SizedBox.shrink()
            : _buildReply(context, reply);
      },
    );
  }

  Future<ThreadEventPreview?> _fetch(String cacheKey) async {
    final session = AccountSession.current;
    try {
      final reply = await Hub.threadLatestReply(roomId, rootEventId);
      if (!session.isCurrent) {
        return null;
      }
      return _resolved[cacheKey] = reply;
    } on HubException {
      if (session.isCurrent) {
        _fetched.remove(cacheKey);
      }
      return null;
    }
  }

  Widget _buildReply(BuildContext context, ThreadEventPreview reply) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(width: 10 * chatFontScale),
        DecoratedBox(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            shape: BoxShape.circle,
          ),
          child: Padding(
            padding: EdgeInsets.all(avatarRing * chatFontScale),
            child: Avatar(
              name: reply.senderName,
              avatarUrl: reply.senderAvatarUrl,
              roomId: roomId,
              radius: avatarRadius * chatFontScale,
            ),
          ),
        ),
        SizedBox(width: 6 * chatFontScale),
        Flexible(
          child: RelativeTimestamp(
            timestamp: reply.timestamp,
            overflow: TextOverflow.ellipsis,
            style: scaledChatTextStyleOrNull(
              Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: color.withValues(alpha: 0.75)),
              chatFontScale,
            ),
          ),
        ),
      ],
    );
  }
}
