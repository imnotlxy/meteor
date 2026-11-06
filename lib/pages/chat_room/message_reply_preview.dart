part of 'chat_room_page.dart';

@visibleForTesting
Widget bubbleReplyPreviewForTesting({
  required ChatMessage message,
  required VoidCallback onTap,
}) => _BubbleReplyPreview(
  message: message,
  details: null,
  isMe: false,
  chatFontScale: 1,
  onTap: onTap,
);

class _BubbleReplyPreview extends StatelessWidget {
  final ChatMessage? message;
  final ChatReplyDetails? details;
  final bool isMe;
  final double chatFontScale;
  final VoidCallback onTap;

  const _BubbleReplyPreview({
    required this.message,
    required this.details,
    required this.isMe,
    required this.chatFontScale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final message = this.message;
    final fetched = details?.preview;
    final title =
        message?.senderName ?? fetched?.senderName ?? l10n.messageOriginal;
    final preview = message != null
        ? message.previewText(l10n)
        : fetched != null
        ? fetched.preview.describeBy(l10n, fetched.senderName)
        : switch (details?.status) {
            ChatReplyStatus.unavailable ||
            ChatReplyStatus.pending ||
            ChatReplyStatus.awaitingTimeline => l10n.messageReplyLoading,
            ChatReplyStatus.error => l10n.messageReplyUnavailable,
            ChatReplyStatus.ready || null => l10n.messageNotLoaded,
          };
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.primary;
    final background = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.14)
        : colorScheme.primary.withValues(alpha: 0.08);
    final borderRadius = BorderRadius.circular(10);
    final previewColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.82)
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      label: l10n.messageJumpToReplied,
      child: Material(
        color: background,
        borderRadius: borderRadius,
        child: InkWell(
          borderRadius: borderRadius,
          mouseCursor: SystemMouseCursors.click,
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => foreground.withValues(
              alpha: states.contains(WidgetState.hovered) ? 0.08 : 0.1,
            ),
          ),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 30,
                  decoration: BoxDecoration(
                    color: foreground,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _scaledChatTextStyleOrNull(
                          textTheme.labelSmall?.copyWith(
                            color: foreground,
                            fontWeight: FontWeight.w700,
                          ),
                          chatFontScale,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        preview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _scaledChatTextStyleOrNull(
                          textTheme.bodySmall?.copyWith(
                            color: previewColor,
                            height: 1.2,
                          ),
                          chatFontScale,
                        ),
                      ),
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
