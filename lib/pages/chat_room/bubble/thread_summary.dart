part of 'message_bubble.dart';

/// Shown under a thread root in the main timeline: the reply count and the
/// latest reply. Tapping it opens the thread.
class ThreadSummaryCard extends StatelessWidget {
  static const double height = 40;
  static const double topGap = 4;

  final String roomId;
  final String rootEventId;
  final ChatThreadSummary summary;
  final double chatFontScale;
  final VoidCallback onTap;

  const ThreadSummaryCard({
    super.key,
    required this.roomId,
    required this.rootEventId,
    required this.summary,
    required this.chatFontScale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = context.l10n;
    final replyCountLabel = summary.replyCountLabel(l10n);

    return Semantics(
      button: true,
      label: l10n.threadOpenSemantics(replyCountLabel),
      excludeSemantics: true,
      child: Material(
        color: colorScheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: colorScheme.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: height,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 10, end: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.forum_outlined,
                    size: 18,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    replyCountLabel,
                    style: scaledChatTextStyleOrNull(
                      theme.textTheme.labelLarge?.copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                      chatFontScale,
                    ),
                  ),
                  Flexible(
                    child: ThreadLatestReply(
                      roomId: roomId,
                      rootEventId: rootEventId,
                      summary: summary,
                      chatFontScale: chatFontScale,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: colorScheme.onSurfaceVariant,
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

/// Avatar and preview of the thread's latest reply. Falls back to fetching
/// the reply when the homeserver's summary did not include a usable one.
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

  const ThreadLatestReply({
    super.key,
    required this.roomId,
    required this.rootEventId,
    required this.summary,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final latestReply = summary.latestReply;
    if (latestReply != null) return _buildReply(latestReply);
    if (summary.replyCount == 0) return const SizedBox.shrink();

    final cacheKey = '$roomId|$rootEventId|${summary.replyCount}';
    return FutureBuilder<ThreadEventPreview?>(
      future: _fetched.putIfAbsent(cacheKey, () => _fetch(cacheKey)),
      initialData: _resolved[cacheKey],
      builder: (context, snapshot) {
        final reply = snapshot.data;
        return reply == null ? const SizedBox.shrink() : _buildReply(reply);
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

  Widget _buildReply(ThreadEventPreview reply) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(width: 10),
        Avatar(
          name: reply.senderName,
          avatarUrl: reply.senderAvatarUrl,
          roomId: roomId,
          radius: 10,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: _ThreadReplyPreviewText(
            reply: reply,
            chatFontScale: chatFontScale,
          ),
        ),
      ],
    );
  }
}

/// "Sender: text" on a single line.
class _ThreadReplyPreviewText extends StatelessWidget {
  final ThreadEventPreview reply;
  final double chatFontScale;

  const _ThreadReplyPreviewText({
    required this.reply,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = scaledChatTextStyleOrNull(
      theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
      chatFontScale,
    );

    return Text.rich(
      TextSpan(
        children: reply.preview.isEmote
            ? [
                TextSpan(
                  text: reply.preview.describeBy(
                    context.l10n,
                    reply.senderName,
                  ),
                ),
              ]
            : [
                TextSpan(
                  text: reply.senderName,
                  style: TextStyle(
                    color: theme.colorScheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                TextSpan(text: '  ${reply.preview.describe(context.l10n)}'),
              ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
}
