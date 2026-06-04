part of 'chat_room_page.dart';

enum _MessageContextAction { reply, edit, copy, delete, moreEmoji }

TextStyle _messageBodyStyleForMessage(
  ChatMessage message,
  TextStyle baseStyle,
) {
  if (!_shouldUseLargeEmojiMessageStyle(message)) {
    return baseStyle;
  }

  final fontSize = baseStyle.fontSize ?? 14;
  return baseStyle.copyWith(fontSize: fontSize * 2.8, height: 1.1);
}

bool _shouldUseLargeEmojiMessageStyle(ChatMessage message) {
  return !message.isSystem &&
      !message.hasImage &&
      _isShortSingleLineEmojiText(message.body);
}

bool _isShortSingleLineEmojiText(String text) {
  if (text.isEmpty || text.contains('\n') || text.contains('\r')) {
    return false;
  }

  final runes = text.runes.toList(growable: false);
  var index = 0;
  var emojiCount = 0;
  while (index < runes.length) {
    final nextIndex = _consumeEmojiCluster(runes, index);
    if (nextIndex == index) {
      return false;
    }

    emojiCount++;
    if (emojiCount > 3) {
      return false;
    }
    index = nextIndex;
  }
  return emojiCount > 0;
}

int _consumeEmojiCluster(List<int> runes, int start) {
  var index = _consumeEmojiCore(runes, start);
  if (index == start) {
    return start;
  }

  index = _consumeEmojiTrailingCodePoints(runes, index);
  while (index < runes.length && runes[index] == 0x200d) {
    final nextIndex = _consumeEmojiCore(runes, index + 1);
    if (nextIndex == index + 1) {
      return start;
    }
    index = _consumeEmojiTrailingCodePoints(runes, nextIndex);
  }
  return index;
}

int _consumeEmojiCore(List<int> runes, int start) {
  if (start >= runes.length) {
    return start;
  }

  final rune = runes[start];
  final keycapEnd = _consumeKeycapEmoji(runes, start);
  if (keycapEnd != start) {
    return keycapEnd;
  }

  if (_isRegionalIndicator(rune)) {
    final nextIndex = start + 1;
    if (nextIndex < runes.length && _isRegionalIndicator(runes[nextIndex])) {
      return nextIndex + 1;
    }
    return start;
  }

  if (!_isEmojiBaseRune(rune)) {
    return start;
  }
  return start + 1;
}

int _consumeKeycapEmoji(List<int> runes, int start) {
  final rune = runes[start];
  if (!_isKeycapBaseRune(rune)) {
    return start;
  }

  var index = start + 1;
  if (index < runes.length && _isVariationSelector(runes[index])) {
    index++;
  }
  if (index < runes.length && runes[index] == 0x20e3) {
    return index + 1;
  }
  return start;
}

int _consumeEmojiTrailingCodePoints(List<int> runes, int start) {
  var index = start;
  while (index < runes.length && _isVariationSelector(runes[index])) {
    index++;
  }
  if (index < runes.length && _isEmojiModifier(runes[index])) {
    index++;
  }
  if (index < runes.length && _isEmojiTagRune(runes[index])) {
    while (index < runes.length && _isEmojiTagRune(runes[index])) {
      index++;
    }
  }
  return index;
}

bool _isKeycapBaseRune(int rune) {
  return rune == 0x23 || rune == 0x2a || (rune >= 0x30 && rune <= 0x39);
}

bool _isRegionalIndicator(int rune) {
  return rune >= 0x1f1e6 && rune <= 0x1f1ff;
}

bool _isVariationSelector(int rune) {
  return rune == 0xfe0e || rune == 0xfe0f;
}

bool _isEmojiModifier(int rune) {
  return rune >= 0x1f3fb && rune <= 0x1f3ff;
}

bool _isEmojiTagRune(int rune) {
  return rune >= 0xe0020 && rune <= 0xe007f;
}

bool _isEmojiBaseRune(int rune) {
  return rune == 0x00a9 ||
      rune == 0x00ae ||
      rune == 0x203c ||
      rune == 0x2049 ||
      rune == 0x2122 ||
      rune == 0x2139 ||
      (rune >= 0x2194 && rune <= 0x2199) ||
      (rune >= 0x21a9 && rune <= 0x21aa) ||
      (rune >= 0x231a && rune <= 0x231b) ||
      rune == 0x2328 ||
      rune == 0x23cf ||
      (rune >= 0x23e9 && rune <= 0x23f3) ||
      (rune >= 0x23f8 && rune <= 0x23fa) ||
      rune == 0x24c2 ||
      (rune >= 0x25aa && rune <= 0x25ab) ||
      rune == 0x25b6 ||
      rune == 0x25c0 ||
      (rune >= 0x25fb && rune <= 0x25fe) ||
      (rune >= 0x2600 && rune <= 0x27bf) ||
      (rune >= 0x2934 && rune <= 0x2935) ||
      (rune >= 0x2b05 && rune <= 0x2b07) ||
      (rune >= 0x2b1b && rune <= 0x2b1c) ||
      rune == 0x2b50 ||
      rune == 0x2b55 ||
      rune == 0x3030 ||
      rune == 0x303d ||
      rune == 0x3297 ||
      rune == 0x3299 ||
      (rune >= 0x1f000 && rune <= 0x1faff);
}

class _MessageBubble extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final double maxBubbleWidth;
  final _MessageTextStyles textStyles;
  final double chatFontScale;
  final bool showSenderName;
  final bool showAvatar;
  final bool isFirstInGroup;
  final bool isLastInGroup;
  final ChatMessage? repliedToMessage;
  final ValueChanged<ChatMessage> onOpenUserProfile;
  final ValueChanged<ChatMessage> onOpenImage;
  final ValueChanged<ChatMessage> onReplyToMessage;
  final ValueChanged<ChatMessage> onEditMessage;
  final bool Function(String eventId, String key) isReactionTogglePending;
  final void Function(String eventId, String key) onToggleReaction;

  const _MessageBubble({
    required this.roomId,
    required this.message,
    required this.maxBubbleWidth,
    required this.textStyles,
    required this.chatFontScale,
    required this.showSenderName,
    required this.showAvatar,
    required this.isFirstInGroup,
    required this.isLastInGroup,
    required this.repliedToMessage,
    required this.onOpenUserProfile,
    required this.onOpenImage,
    required this.onReplyToMessage,
    required this.onEditMessage,
    required this.isReactionTogglePending,
    required this.onToggleReaction,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;

    final bubbleColor = isMe
        ? colorScheme.primary
        : colorScheme.surfaceContainerHigh;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      isMe ? textStyles.outgoingBodyStyle : textStyles.incomingBodyStyle,
    );
    final bodyMaxWidth = (maxBubbleWidth - 28)
        .clamp(0, double.infinity)
        .toDouble();
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly =
        message.hasImage && message.body.isEmpty && !hasReplyPreview;
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = _HistoryExtentEstimator.imagePreviewSize(
      message,
      imageMaxWidth,
    );
    final bubblePadding = isImageOnly
        ? EdgeInsets.zero
        : const EdgeInsets.symmetric(horizontal: 14, vertical: 10);
    final messageContent = message.hasImage
        ? _ImageMessageContent(
            roomId: roomId,
            message: message,
            imageSize: imageSize,
            imageBorderRadius: isImageOnly
                ? BorderRadius.zero
                : const BorderRadius.all(Radius.circular(8)),
            bodyStyle: bodyStyle,
            onOpenImage: onOpenImage,
          )
        : _CachedMessageText(
            cacheId: message.id,
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
          );

    final bubbleContent = hasReplyPreview
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _BubbleReplyPreview(
                message: repliedToMessage,
                isMe: isMe,
                chatFontScale: chatFontScale,
              ),
              const SizedBox(height: 8),
              messageContent,
            ],
          )
        : messageContent;
    final outerTopSpacing = isFirstInGroup ? 12.0 : 2.0;
    const avatarSlotWidth = 32.0;
    const avatarBubbleGap = 4.0;
    final senderLeftInset = avatarSlotWidth + avatarBubbleGap;

    return Padding(
      padding: EdgeInsets.only(top: outerTopSpacing),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: isMe
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        children: [
          if (!isMe)
            SizedBox(
              width: avatarSlotWidth,
              child: showAvatar
                  ? Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: _ParticipantAvatar(
                        roomId: roomId,
                        name: message.senderName,
                        avatarUrl: message.senderAvatarUrl,
                        onTap: () => onOpenUserProfile(message),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          if (!isMe) const SizedBox(width: avatarBubbleGap),
          Flexible(
            child: Column(
              crossAxisAlignment: isMe
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: [
                if (showSenderName && !isMe)
                  Padding(
                    padding: EdgeInsets.only(
                      left: showAvatar ? 0 : senderLeftInset,
                      bottom: 4,
                    ),
                    child: _CachedMessageText(
                      cacheId: 'sender-${message.id}',
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                if (showSenderName && isMe)
                  Padding(
                    padding: const EdgeInsets.only(right: 12, bottom: 4),
                    child: _CachedMessageText(
                      cacheId: 'sender-${message.id}',
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                GestureDetector(
                  onLongPressStart: (details) =>
                      _showContextMenu(context, details.globalPosition),
                  onSecondaryTapDown: (details) =>
                      _showContextMenu(context, details.globalPosition),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                    child: Container(
                      padding: bubblePadding,
                      decoration: BoxDecoration(
                        color: bubbleColor,
                        borderRadius: _bubbleRadius(),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Stack(
                        children: [
                          bubbleContent,
                          if (message.isEdited)
                            Positioned(
                              right: isImageOnly ? 4 : -3,
                              bottom: isImageOnly ? 4 : -2,
                              child: _EditedMessageIndicator(isMe: isMe),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (message.reactions.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                      child: _MessageReactionChips(
                        reactions: message.reactions,
                        chatFontScale: chatFontScale,
                        alignment: isMe
                            ? WrapAlignment.end
                            : WrapAlignment.start,
                        isReactionPending: _isReactionPending,
                        onReact: _toggleReaction,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    unawaited(HapticFeedback.mediumImpact());
    Object? action = await _showCompactContextMenu(context, position);
    if (!context.mounted || action == null) {
      return;
    }

    if (action == _MessageContextAction.moreEmoji) {
      action = await _showEmojiPickerContextMenu(context, position);
      if (!context.mounted || action == null) {
        return;
      }
    }

    if (action is String) {
      _toggleReaction(action);
      return;
    }

    switch (action) {
      case _MessageContextAction.reply:
        onReplyToMessage(message);
      case _MessageContextAction.edit:
        onEditMessage(message);
      case _MessageContextAction.copy:
        await Clipboard.setData(ClipboardData(text: message.body));
      case _MessageContextAction.delete:
        final eventId = message.eventId;
        if (eventId == null) {
          return;
        }
        DeleteChatMessage(roomId: roomId, eventId: eventId).sendSignalToRust();
      case _MessageContextAction.moreEmoji:
        break;
    }
  }

  Future<Object?> _showCompactContextMenu(
    BuildContext context,
    Offset position,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    return showMenu<Object>(
      context: context,
      position: _menuPosition(position),
      constraints: const BoxConstraints(minWidth: 320, maxWidth: 360),
      items: [
        _PlainPopupMenuEntry(
          height: 56,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: _QuickReactionMenuRow(
            canReact: message.eventId != null && !message.isSystem,
            isReactionPending: _isReactionPending,
          ),
        ),
        const PopupMenuDivider(height: 1),
        if (message.eventId != null)
          const PopupMenuItem(
            value: _MessageContextAction.reply,
            child: ListTile(
              leading: Icon(Icons.reply_rounded),
              title: Text('Reply'),
            ),
          ),
        if (message.canEdit && message.eventId != null)
          const PopupMenuItem(
            value: _MessageContextAction.edit,
            child: ListTile(
              leading: Icon(Icons.edit_rounded),
              title: Text('Edit'),
            ),
          ),
        const PopupMenuItem(
          value: _MessageContextAction.copy,
          child: ListTile(
            leading: Icon(Icons.copy_outlined),
            title: Text('Copy message'),
          ),
        ),
        if (message.canDelete && message.eventId != null)
          PopupMenuItem(
            value: _MessageContextAction.delete,
            child: ListTile(
              leading: Icon(Icons.delete_outline, color: colorScheme.error),
              title: Text(
                'Delete message',
                style: TextStyle(color: colorScheme.error),
              ),
            ),
          ),
      ],
    );
  }

  Future<Object?> _showEmojiPickerContextMenu(
    BuildContext context,
    Offset position,
  ) {
    return showMenu<Object>(
      context: context,
      position: _menuPosition(position),
      constraints: const BoxConstraints(minWidth: 336, maxWidth: 420),
      items: [
        _PlainPopupMenuEntry(
          height: 420,
          padding: EdgeInsets.zero,
          child: _EmojiPickerMenu(isReactionPending: _isReactionPending),
        ),
      ],
    );
  }

  RelativeRect _menuPosition(Offset position) {
    return RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      position.dx,
      position.dy,
    );
  }

  void _toggleReaction(String emoji) {
    final eventId = message.eventId;
    if (eventId == null || message.isSystem || _isReactionPending(emoji)) {
      return;
    }
    onToggleReaction(eventId, emoji.trim());
  }

  bool _isReactionPending(String emoji) {
    final eventId = message.eventId;
    if (eventId == null) {
      return false;
    }
    return isReactionTogglePending(eventId, emoji);
  }

  BorderRadius _bubbleRadius() {
    const radius = Radius.circular(12);
    return const BorderRadius.all(radius);
  }
}

class _PlainPopupMenuEntry extends PopupMenuEntry<Object> {
  @override
  final double height;
  final EdgeInsetsGeometry padding;
  final Widget child;

  const _PlainPopupMenuEntry({
    required this.height,
    required this.child,
    this.padding = EdgeInsets.zero,
  });

  @override
  bool represents(Object? value) => false;

  @override
  State<_PlainPopupMenuEntry> createState() => _PlainPopupMenuEntryState();
}

class _PlainPopupMenuEntryState extends State<_PlainPopupMenuEntry> {
  @override
  Widget build(BuildContext context) {
    return Padding(padding: widget.padding, child: widget.child);
  }
}

class _QuickReactionMenuRow extends StatelessWidget {
  final bool canReact;
  final bool Function(String emoji) isReactionPending;

  const _QuickReactionMenuRow({
    required this.canReact,
    required this.isReactionPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final emoji in _quickReactionEmojis)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 1),
            child: _EmojiMenuButton(
              emoji: emoji,
              enabled: canReact && !isReactionPending(emoji),
              onSelected: (emoji) => Navigator.of(context).pop(emoji),
            ),
          ),
        const SizedBox(width: 4),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(18),
          ),
          child: IconButton(
            tooltip: 'More emojis',
            icon: Icon(
              Icons.add_reaction_outlined,
              color: colorScheme.onSecondaryContainer,
            ),
            onPressed: canReact
                ? () =>
                      Navigator.of(context).pop(_MessageContextAction.moreEmoji)
                : null,
          ),
        ),
      ],
    );
  }
}

class _EmojiPickerMenu extends StatelessWidget {
  final bool Function(String emoji) isReactionPending;

  const _EmojiPickerMenu({required this.isReactionPending});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DefaultTabController(
      length: _emojiCategories.length,
      child: SizedBox(
        width: 380,
        height: 420,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
              child: Row(
                children: [
                  Icon(Icons.add_reaction_outlined, color: colorScheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'React with emoji',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            TabBar(
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              labelColor: colorScheme.primary,
              unselectedLabelColor: colorScheme.onSurfaceVariant,
              indicatorColor: colorScheme.primary,
              tabs: [
                for (final category in _emojiCategories)
                  Tab(text: category.label),
              ],
            ),
            Expanded(
              child: TabBarView(
                children: [
                  for (final category in _emojiCategories)
                    _EmojiGrid(
                      emojis: category.emojis,
                      isReactionPending: isReactionPending,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmojiGrid extends StatelessWidget {
  final List<String> emojis;
  final bool Function(String emoji) isReactionPending;

  const _EmojiGrid({required this.emojis, required this.isReactionPending});

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      padding: const EdgeInsets.all(12),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 8,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
      ),
      itemCount: emojis.length,
      itemBuilder: (context, index) {
        final emoji = emojis[index];
        return _EmojiMenuButton(
          emoji: emoji,
          enabled: !isReactionPending(emoji),
          onSelected: (emoji) => Navigator.of(context).pop(emoji),
        );
      },
    );
  }
}

class _EmojiMenuButton extends StatelessWidget {
  final String emoji;
  final bool enabled;
  final ValueChanged<String> onSelected;

  const _EmojiMenuButton({
    required this.emoji,
    required this.onSelected,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: enabled ? () => onSelected(emoji) : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: enabled
              ? colorScheme.surfaceContainerHighest
              : colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(18),
        ),
        width: 40,
        height: 40,
        child: Text(emoji, style: const TextStyle(fontSize: 22)),
      ),
    );
  }
}

class _MessageReactionChips extends StatelessWidget {
  final List<ChatMessageReaction> reactions;
  final double chatFontScale;
  final WrapAlignment alignment;
  final bool Function(String emoji) isReactionPending;
  final ValueChanged<String> onReact;

  const _MessageReactionChips({
    required this.reactions,
    required this.chatFontScale,
    required this.alignment,
    required this.isReactionPending,
    required this.onReact,
  });

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      alignment: alignment,
      children: [
        for (final reaction in reactions)
          _MessageReactionChip(
            reaction: reaction,
            chatFontScale: chatFontScale,
            isPending: isReactionPending(reaction.key),
            onReact: onReact,
          ),
      ],
    );
  }
}

class _MessageReactionChip extends StatelessWidget {
  static const double _maxReactionKeyWidth = 96;

  final ChatMessageReaction reaction;
  final double chatFontScale;
  final bool isPending;
  final ValueChanged<String> onReact;

  const _MessageReactionChip({
    required this.reaction,
    required this.chatFontScale,
    required this.isPending,
    required this.onReact,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final backgroundColor = reaction.isMe
        ? colorScheme.primaryContainer
        : colorScheme.surfaceContainerHighest;
    final foregroundColor = reaction.isMe
        ? colorScheme.onPrimaryContainer
        : colorScheme.onSurfaceVariant;

    return AnimatedOpacity(
      duration: const Duration(milliseconds: 140),
      opacity: isPending ? 0.62 : 1,
      child: Material(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: isPending ? null : () => onReact(reaction.key),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: _maxReactionKeyWidth,
                  ),
                  child: Text(
                    reaction.key,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _scaledChatTextStyle(
                      const TextStyle(fontSize: 14),
                      chatFontScale,
                    ),
                  ),
                ),
                if (reaction.count > 1) ...[
                  const SizedBox(width: 4),
                  Text(
                    reaction.count.toString(),
                    style: _scaledChatTextStyleOrNull(
                      Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: foregroundColor,
                        fontWeight: FontWeight.w700,
                      ),
                      chatFontScale,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EditedMessageIndicator extends StatelessWidget {
  final bool isMe;

  const _EditedMessageIndicator({required this.isMe});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.86)
        : colorScheme.onSurfaceVariant;
    final background = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.14)
        : colorScheme.surfaceContainerHighest.withValues(alpha: 0.84);

    return Tooltip(
      message: 'Edited',
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Icon(Icons.edit_rounded, size: 9, color: foreground),
        ),
      ),
    );
  }
}

class _BubbleReplyPreview extends StatelessWidget {
  final ChatMessage? message;
  final bool isMe;
  final double chatFontScale;

  const _BubbleReplyPreview({
    required this.message,
    required this.isMe,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final title = message?.senderName ?? 'Original message';
    final preview = message?.previewText ?? 'Message not loaded';
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.primary;
    final background = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.14)
        : colorScheme.primary.withValues(alpha: 0.08);
    final previewColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.82)
        : colorScheme.onSurfaceVariant;

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(10),
      ),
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
    );
  }
}

class _ImageMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final Size imageSize;
  final BorderRadius imageBorderRadius;
  final TextStyle bodyStyle;
  final ValueChanged<ChatMessage> onOpenImage;

  const _ImageMessageContent({
    required this.roomId,
    required this.message,
    required this.imageSize,
    required this.imageBorderRadius,
    required this.bodyStyle,
    required this.onOpenImage,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _MessageImagePreview(
          roomId: roomId,
          imageSource: message.imageSource!,
          imageThumbnailSource: message.imageThumbnailSource,
          width: imageSize.width,
          height: imageSize.height,
          borderRadius: imageBorderRadius,
          onTap: () => onOpenImage(message),
        ),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _CachedMessageText(
            cacheId: message.id,
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
          ),
        ],
      ],
    );
  }
}

class _MessageImagePreview extends StatefulWidget {
  final String roomId;
  final String imageSource;
  final String? imageThumbnailSource;
  final double width;
  final double height;
  final BorderRadius borderRadius;
  final VoidCallback? onTap;

  const _MessageImagePreview({
    required this.roomId,
    required this.imageSource,
    required this.imageThumbnailSource,
    required this.width,
    required this.height,
    required this.borderRadius,
    this.onTap,
  });

  @override
  State<_MessageImagePreview> createState() => _MessageImagePreviewState();
}

class _MessageImagePreviewState extends State<_MessageImagePreview> {
  static final _MessageImageRepository _repository =
      _MessageImageRepository.instance;

  _MessageImageSubscription? _subscription;
  Timer? _retryTimer;
  String? _activeKey;
  Uint8List? _bytes;
  bool _isUnavailable = false;

  @override
  void initState() {
    super.initState();
    _syncImageRequest();
  }

  @override
  void didUpdateWidget(covariant _MessageImagePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.imageSource != widget.imageSource ||
        oldWidget.imageThumbnailSource != widget.imageThumbnailSource ||
        oldWidget.width != widget.width ||
        oldWidget.height != widget.height) {
      _syncImageRequest();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _subscription?.cancel();
    super.dispose();
  }

  void _syncImageRequest() {
    final key = _repository.buildKey(widget.roomId, widget.imageSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleImageChanged);
    }

    _bytes = _repository.cachedBytesFor(key);
    _isUnavailable = _repository.isUnavailable(key);
    if (_bytes == null) {
      _repository.request(
        roomId: widget.roomId,
        imageSource: widget.imageSource,
        imageThumbnailSource: widget.imageThumbnailSource,
        width: widget.width.ceil(),
        height: widget.height.ceil(),
      );
    }
    if (_bytes == null) {
      _scheduleRetry();
    } else {
      _retryTimer?.cancel();
    }
  }

  void _scheduleRetry() {
    if (_retryTimer?.isActive ?? false) {
      return;
    }

    _retryTimer = Timer(_MessageImageRepository.retryDelay, () {
      if (mounted) {
        setState(_syncImageRequest);
      }
    });
  }

  void _handleImageChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncImageRequest);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bytes = _bytes;

    return GestureDetector(
      onTap: widget.onTap,
      behavior: HitTestBehavior.opaque,
      child: ClipRRect(
        borderRadius: widget.borderRadius,
        child: SizedBox(
          width: widget.width,
          height: widget.height,
          child: ColoredBox(
            color: colorScheme.surfaceContainerHighest,
            child: bytes == null
                ? Icon(
                    _isUnavailable
                        ? Icons.broken_image_outlined
                        : Icons.image_outlined,
                    color: colorScheme.onSurfaceVariant,
                  )
                : Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stackTrace) => Icon(
                      Icons.broken_image_outlined,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

class _ParticipantAvatar extends StatelessWidget {
  final String roomId;
  final String name;
  final String? avatarUrl;
  final VoidCallback onTap;

  const _ParticipantAvatar({
    required this.roomId,
    required this.name,
    required this.avatarUrl,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Open $name profile',
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(2),
            child: Avatar(
              name: name,
              avatarUrl: avatarUrl,
              roomId: roomId,
              radius: 14,
            ),
          ),
        ),
      ),
    );
  }
}
