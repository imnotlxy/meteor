part of 'chat_room_page.dart';

/// Popped by the quick reaction bar to open the full emoji picker.
enum _ReactionBarAction { moreEmoji }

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
  if (message.isSystem ||
      message.hasImage ||
      message.hasAudio ||
      message.hasFile) {
    return false;
  }
  final formattedBody = message.formattedBody;
  if (formattedBody != null &&
      _MessageMarkupCache.instance.obtain(formattedBody).isShortEmoticonOnly) {
    return true;
  }
  return _isShortSingleLineEmojiText(message.body);
}

bool _isShortSingleLineEmojiText(String text) {
  if (text.contains('\n') || text.contains('\r')) {
    return false;
  }
  final emojiCount = _emojiClusterCount(text);
  return emojiCount != null && emojiCount > 0 && emojiCount <= 3;
}

/// Number of emoji in [text], or `null` if it contains anything else.
int? _emojiClusterCount(String text) {
  final runes = text.runes.toList(growable: false);
  var index = 0;
  var emojiCount = 0;
  while (index < runes.length) {
    final nextIndex = _consumeEmojiCluster(runes, index);
    if (nextIndex == index) {
      return null;
    }
    emojiCount++;
    index = nextIndex;
  }
  return emojiCount;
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

/// Lets a message be dragged left and commits a reply past the threshold.
class _SwipeToReply extends StatefulWidget {
  final bool enabled;
  final VoidCallback onReply;
  final Widget child;

  const _SwipeToReply({
    super.key,
    required this.enabled,
    required this.onReply,
    required this.child,
  });

  @override
  State<_SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<_SwipeToReply> {
  static const double _replyThreshold = 64;
  static const double _maximumDragDistance = 88;
  static const Duration _settleDuration = Duration(milliseconds: 180);

  double _dragDistance = 0;
  bool _isDragging = false;
  bool _didTriggerFeedback = false;

  void _handleDragStart(DragStartDetails details) {
    setState(() {
      _isDragging = true;
      _didTriggerFeedback = false;
    });
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    final nextDistance = (_dragDistance - details.delta.dx)
        .clamp(0.0, _maximumDragDistance)
        .toDouble();
    if (nextDistance == _dragDistance) {
      return;
    }

    if (!_didTriggerFeedback && nextDistance >= _replyThreshold) {
      _didTriggerFeedback = true;
      unawaited(HapticFeedback.mediumImpact());
    }
    setState(() => _dragDistance = nextDistance);
  }

  void _handleDragEnd(DragEndDetails details) {
    final shouldReply = _dragDistance >= _replyThreshold;
    _settle();
    if (shouldReply) {
      widget.onReply();
    }
  }

  void _settle() {
    setState(() {
      _isDragging = false;
      _dragDistance = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return widget.child;
    }

    final colorScheme = Theme.of(context).colorScheme;
    final progress = (_dragDistance / _replyThreshold)
        .clamp(0.0, 1.0)
        .toDouble();
    final indicatorSize = 34.0 + progress * 4;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: _handleDragStart,
      onHorizontalDragUpdate: _handleDragUpdate,
      onHorizontalDragEnd: _handleDragEnd,
      onHorizontalDragCancel: _settle,
      child: Stack(
        alignment: Alignment.centerRight,
        children: [
          Positioned(
            right: 10,
            child: Opacity(
              opacity: progress,
              child: Container(
                width: indicatorSize,
                height: indicatorSize,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: progress >= 1
                      ? colorScheme.primary
                      : colorScheme.surfaceContainerHighest,
                ),
                child: Icon(
                  Icons.reply_rounded,
                  size: 20,
                  color: progress >= 1
                      ? colorScheme.onPrimary
                      : colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          AnimatedContainer(
            duration: _isDragging ? Duration.zero : _settleDuration,
            curve: Curves.easeOutCubic,
            transform: Matrix4.translationValues(-_dragDistance, 0, 0),
            child: widget.child,
          ),
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  final String roomId;
  final String? threadRootEventId;

  /// The event the shown focused timeline was loaded around, if any; actions
  /// on the message go to that timeline.
  final String? focusedEventId;
  final ChatMessage message;
  final double maxBubbleWidth;
  final _MessageTextStyles textStyles;
  final double chatFontScale;
  final bool showSenderName;
  final bool showAvatar;
  final bool isFirstInGroup;
  final bool isLastInGroup;
  final ChatMessage? repliedToMessage;

  /// Quoted when [repliedToMessage] isn't loaded.
  final ChatReplyDetails? replyDetails;
  final List<_ReadReceiptUser> readReceipts;
  final ValueChanged<ChatMessage> onOpenUserProfile;
  final ValueChanged<String> onOpenUserProfileByUserId;
  final ValueChanged<ChatMessage> onMention;
  final ValueChanged<ChatMessage> onOpenImage;
  final ValueChanged<ChatMessage> onReplyToMessage;
  final ValueChanged<ChatMessage> onEditMessage;
  final ValueChanged<ChatMessage> onSelectMessage;
  final ValueChanged<String> onOpenReplyTarget;
  final bool Function(String eventId, String key) isReactionTogglePending;
  final void Function(String eventId, String key, {String? shortcode})
  onToggleReaction;
  final void Function(String pollEventId, String answerId) onVotePoll;
  final ValueChanged<String> onEndPoll;
  final ValueChanged<String>? onOpenThread;
  final ValueChanged<String>? onReplyInThread;

  const _MessageBubble({
    required this.roomId,
    required this.threadRootEventId,
    required this.focusedEventId,
    required this.message,
    required this.maxBubbleWidth,
    required this.textStyles,
    required this.chatFontScale,
    required this.showSenderName,
    required this.showAvatar,
    required this.isFirstInGroup,
    required this.isLastInGroup,
    required this.repliedToMessage,
    required this.replyDetails,
    required this.readReceipts,
    required this.onOpenUserProfile,
    required this.onOpenUserProfileByUserId,
    required this.onMention,
    required this.onOpenImage,
    required this.onReplyToMessage,
    required this.onEditMessage,
    required this.onSelectMessage,
    required this.onOpenReplyTarget,
    required this.isReactionTogglePending,
    required this.onToggleReaction,
    required this.onVotePoll,
    required this.onEndPoll,
    required this.onOpenThread,
    required this.onReplyInThread,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;
    final threadSummary = message.threadSummary;
    final onOpenThread = this.onOpenThread;
    final eventId = message.eventId;

    final bubbleColor = isMe
        ? colorScheme.primary
        : colorScheme.surfaceContainerHigh;
    final mentionColor = isMe
        ? Color.lerp(colorScheme.primary, colorScheme.shadow, 0.28)!
        : Color.lerp(colorScheme.primary, colorScheme.surface, 0.72)!;
    final linkColor = isMe ? null : colorScheme.primary;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      isMe ? textStyles.outgoingBodyStyle : textStyles.incomingBodyStyle,
    );
    final bodyMaxWidth = (maxBubbleWidth - 28)
        .clamp(0, double.infinity)
        .toDouble();
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly = _HistoryExtentEstimator.isImageOnly(message);
    final isBareSticker = message.isSticker && isImageOnly;
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = _HistoryExtentEstimator.imagePreviewSize(
      message,
      imageMaxWidth,
    );
    final bubblePadding = isImageOnly
        ? EdgeInsets.zero
        : const EdgeInsets.fromLTRB(14, 10, 14, 10);
    final footerInlinesWithBody = _MessageBubbleFooter.canInlineWithBody(
      message,
    );
    final bodyTrailingInset = footerInlinesWithBody
        ? _MessageBubbleFooter.measureWidth(
                message: message,
                style: textStyles.timestampStyle,
                textScaler: MediaQuery.textScalerOf(context),
              ) +
              _MessageBubbleFooter.inlineGap
        : null;
    final messageContent = message.hasImage
        ? _ImageMessageContent(
            roomId: roomId,
            message: message,
            imageSize: imageSize,
            imageBorderRadius: isImageOnly && !isBareSticker
                ? BorderRadius.zero
                : const BorderRadius.all(Radius.circular(12)),
            bodyStyle: bodyStyle,
            onOpenImage: onOpenImage,
            onMentionTap: onOpenUserProfileByUserId,
            mentionColor: mentionColor,
            linkColor: linkColor,
            bodyTrailingInset: bodyTrailingInset,
          )
        : message.video != null && message.fileSource != null
        ? _VideoMessageContent(
            roomId: roomId,
            message: message,
            size: _HistoryExtentEstimator.videoPreviewSize(
              message,
              bodyMaxWidth,
            ),
            bodyStyle: bodyStyle,
            onMentionTap: onOpenUserProfileByUserId,
            mentionColor: mentionColor,
            linkColor: linkColor,
            bodyTrailingInset: bodyTrailingInset,
          )
        : message.hasAudio
        ? _AudioMessageContent(
            roomId: roomId,
            message: message,
            bodyStyle: bodyStyle,
            onMentionTap: onOpenUserProfileByUserId,
            mentionColor: mentionColor,
            linkColor: linkColor,
            bodyTrailingInset: bodyTrailingInset,
          )
        : message.hasFile
        ? _FileMessageContent(
            roomId: roomId,
            message: message,
            bodyStyle: bodyStyle,
            onMentionTap: onOpenUserProfileByUserId,
            mentionColor: mentionColor,
            linkColor: linkColor,
            bodyTrailingInset: bodyTrailingInset,
          )
        : message.hasPoll
        ? _PollMessageContent(
            message: message,
            chatFontScale: chatFontScale,
            onVote: switch (message.eventId) {
              final eventId? => (answerId) => onVotePoll(eventId, answerId),
              null => null,
            },
            onEndPoll: () {
              final eventId = message.eventId;
              if (eventId != null) {
                onEndPoll(eventId);
              }
            },
          )
        : _MessageText(
            text: message.displayBody(context.l10n),
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onOpenUserProfileByUserId,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
          );

    final mainContent = hasReplyPreview
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _BubbleReplyPreview(
                message: repliedToMessage,
                details: replyDetails,
                isMe: isMe,
                chatFontScale: chatFontScale,
                onTap: () {
                  final replyToEventId = message.replyToEventId;
                  if (replyToEventId != null) {
                    onOpenReplyTarget(replyToEventId);
                  }
                },
              ),
              const SizedBox(height: 8),
              messageContent,
            ],
          )
        : messageContent;
    final footer = _MessageBubbleFooter(
      message: message,
      isMe: isMe,
      style: textStyles.timestampStyle,
      overlaysImage: isImageOnly,
    );
    final bubbleContent = isImageOnly
        ? Stack(
            children: [
              mainContent,
              Positioned(right: 6, bottom: 6, child: footer),
            ],
          )
        : footerInlinesWithBody
        // The body text reserves [bodyTrailingInset] after its last character,
        // so the footer can sit in that gap on the last line or on the extra
        // line the paragraph wrapped it onto.
        ? Stack(
            children: [
              mainContent,
              PositionedDirectional(end: 0, bottom: 1, child: footer),
            ],
          )
        : _ContentWithTrailingFooter(
            gap: _MessageBubbleFooter.topGap,
            textDirection: Directionality.of(context),
            children: [mainContent, footer],
          );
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
                        onMention: () => onMention(message),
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
                    child: _MessageText(
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                if (showSenderName && isMe)
                  Padding(
                    padding: const EdgeInsets.only(right: 12, bottom: 4),
                    child: _MessageText(
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (message.sendState != null)
                      _SendStatusSlot(
                        state: message.sendState!,
                        onTapUnsent: () => _showUnsentMessageActions(context),
                      ),
                    Flexible(
                      child: Builder(
                        builder: (bubbleContext) => GestureDetector(
                          onTap: message.hasUnsentActions
                              ? () => _showUnsentMessageActions(context)
                              : null,
                          onLongPressStart: (details) => _showContextMenu(
                            bubbleContext,
                            details.globalPosition,
                            fromPointer: false,
                          ),
                          onSecondaryTapDown: (details) => _showContextMenu(
                            bubbleContext,
                            details.globalPosition,
                            fromPointer: true,
                          ),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: maxBubbleWidth,
                            ),
                            child: Container(
                              padding: bubblePadding,
                              decoration: isBareSticker
                                  ? null
                                  : BoxDecoration(
                                      color: bubbleColor,
                                      borderRadius: _bubbleRadius(),
                                    ),
                              clipBehavior: isBareSticker
                                  ? Clip.none
                                  : Clip.antiAlias,
                              child: bubbleContent,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                if (message.sendState != null &&
                    message.hasAttachment &&
                    message.transactionId != null)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                    child: _UploadProgressCaption(
                      transactionId: message.transactionId!,
                    ),
                  ),
                if (message.isSendFailed)
                  Padding(
                    padding: const EdgeInsets.only(top: 4, right: 2),
                    child: _SendFailedCaption(
                      onTap: () => _showUnsentMessageActions(context),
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
                if (threadSummary != null &&
                    onOpenThread != null &&
                    eventId != null)
                  Padding(
                    padding: const EdgeInsets.only(
                      top: _ThreadSummaryCard.topGap,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                      child: _ThreadSummaryCard(
                        roomId: roomId,
                        rootEventId: eventId,
                        summary: threadSummary,
                        chatFontScale: chatFontScale,
                        onTap: () => onOpenThread(eventId),
                      ),
                    ),
                  ),
                if (readReceipts.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: _ReadReceiptIndicator(
                      roomId: roomId,
                      readers: readReceipts,
                      onTap: () => _showReadReceipts(context),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showUnsentMessageActions(BuildContext context) async {
    final transactionId = message.transactionId;
    if (transactionId == null) {
      return;
    }
    final action = await showModalBottomSheet<_UnsentMessageAction>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => _UnsentMessageActionsSheet(
        onSelected: (action) => Navigator.of(sheetContext).pop(action),
      ),
    );
    if (action == null || !context.mounted) {
      return;
    }
    try {
      switch (action) {
        case _UnsentMessageAction.retry:
          await Hub.retryMessage(
            roomId,
            transactionId,
            threadRootEventId: threadRootEventId,
          );
        case _UnsentMessageAction.discard:
          await Hub.discardUnsentMessage(
            roomId,
            transactionId,
            threadRootEventId: threadRootEventId,
          );
      }
    } on HubException catch (error) {
      if (context.mounted) {
        showHubErrorSnackBar(context, switch (action) {
          _UnsentMessageAction.retry => context.l10n.messageResendFailed,
          _UnsentMessageAction.discard => context.l10n.messageDiscardFailed,
        }, error);
      }
    }
  }

  Future<void> _showReadReceipts(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final maxHeight = MediaQuery.heightOf(sheetContext) * 0.6;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Text(
                    sheetContext.l10n.messageReadBy(readReceipts.length),
                    style: Theme.of(sheetContext).textTheme.titleMedium,
                  ),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: readReceipts.length,
                    itemBuilder: (context, index) {
                      final reader = readReceipts[index];
                      return ListTile(
                        leading: Avatar(
                          name: reader.displayName,
                          avatarUrl: reader.avatarUrl,
                          roomId: roomId,
                          radius: 18,
                        ),
                        title: Text(reader.displayName),
                        subtitle: reader.displayName == reader.userId
                            ? null
                            : Text(reader.userId),
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          onOpenUserProfileByUserId(reader.userId);
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showContextMenu(
    BuildContext context,
    Offset position, {
    required bool fromPointer,
  }) async {
    unawaited(HapticFeedback.mediumImpact());
    Object? action = await _showCompactContextMenu(
      context,
      position,
      fromPointer: fromPointer,
    );
    if (!context.mounted || action == null) {
      return;
    }

    if (action == _ReactionBarAction.moreEmoji) {
      action = await _showEmojiPickerContextMenu(context, position);
      if (!context.mounted || action == null) {
        return;
      }
    }

    if (action is String) {
      _toggleReaction(action);
      return;
    }
    if (action is ImagePackImage) {
      _toggleReaction(action.url, shortcode: action.shortcode);
      return;
    }

    if (action is! MessageMenuAction) {
      return;
    }
    switch (action) {
      case MessageMenuAction.reply:
        onReplyToMessage(message);
      case MessageMenuAction.replyInThread:
        final eventId = message.eventId;
        if (eventId != null) {
          onReplyInThread?.call(eventId);
        }
      case MessageMenuAction.edit:
        onEditMessage(message);
      case MessageMenuAction.selectText:
        await _showTextSelectionSheet(context);
      case MessageMenuAction.copy:
        await _copyMessageBody(context);
      case MessageMenuAction.forward:
        final summary = await showForwardMessagePage(
          context,
          sourceRoomId: roomId,
          sourceThreadRootEventId: threadRootEventId,
          sourceFocusedEventId: focusedEventId,
          messages: [message],
        );
        if (context.mounted && summary != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(summary)));
        }
      case MessageMenuAction.select:
        onSelectMessage(message);
      case MessageMenuAction.pin:
        await _setPinned(context, isPinned: true);
      case MessageMenuAction.unpin:
        await _setPinned(context, isPinned: false);
      case MessageMenuAction.report:
        await _confirmAndReportMessage(context);
      case MessageMenuAction.delete:
        final eventId = message.eventId;
        if (eventId == null) {
          return;
        }
        final shouldDelete = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => const _DeleteMessageDialog(),
        );
        if (shouldDelete != true || !context.mounted) {
          return;
        }
        try {
          await Hub.deleteMessage(
            roomId,
            eventId,
            threadRootEventId: threadRootEventId,
            focusedEventId: focusedEventId,
          );
        } on HubException catch (error) {
          if (context.mounted) {
            showHubErrorSnackBar(
              context,
              context.l10n.messageDeleteFailed,
              error,
            );
          }
        }
      case MessageMenuAction.transcribeAudio:
        await _MessageAudioTranscriptionRepository.instance.transcribe(
          roomId: roomId,
          message: message,
        );
      case MessageMenuAction.addToMyStickers:
        await _addStickerToUserPack(context);
    }
  }

  Future<void> _addStickerToUserPack(BuildContext context) async {
    final url = message.plainImageUrl;
    if (url == null) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    final session = AccountSession.current;
    try {
      final packs = await Hub.addImageToUserPack(
        image: ImagePackImage(
          shortcode: _shortcodeSuggestion(message.body),
          url: url,
          body: message.body.trim().isEmpty ? null : message.body.trim(),
          width: message.imageWidth,
          height: message.imageHeight,
          isEmoticon: false,
        ),
        roomId: roomId,
      );
      _ImagePackStore.instance.store(roomId, packs, requestedIn: session);
      messenger.showSnackBar(
        SnackBar(content: Text(l10n.messageAddedToStickers)),
      );
    } on HubException catch (error) {
      showHubErrorSnackBarOn(
        messenger,
        l10n.messageAddToStickersFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
  }

  Future<void> _setPinned(
    BuildContext context, {
    required bool isPinned,
  }) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    try {
      if (isPinned) {
        await Hub.pinMessage(roomId, eventId);
      } else {
        await Hub.unpinMessage(roomId, eventId);
      }
    } on HubException catch (error) {
      if (context.mounted) {
        showHubErrorSnackBar(
          context,
          isPinned
              ? context.l10n.messagePinFailed
              : context.l10n.messageUnpinFailed,
          error,
        );
      }
    }
  }

  Future<void> _copyMessageBody(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: message.body));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(context.l10n.messageCopied)));
    }
  }

  /// The visible part of the bubble, kept clear of the scrim while the menu
  /// is open. Clipping to the timeline keeps a bubble scrolled half under the
  /// app bar from punching a hole through the bar.
  Rect _bubbleRect(BuildContext context, Offset position) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) {
      return Rect.fromLTWH(position.dx, position.dy, 0, 0);
    }
    final bubble = box.localToGlobal(Offset.zero) & box.size;
    final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) {
      return bubble;
    }
    final visible = viewport.localToGlobal(Offset.zero) & viewport.size;
    return visible.overlaps(bubble) ? bubble.intersect(visible) : bubble;
  }

  Future<Object?> _showCompactContextMenu(
    BuildContext context,
    Offset position, {
    required bool fromPointer,
  }) {
    final l10n = context.l10n;
    final actions = MessageMenuActions.forMessage(
      message,
      canReplyInThread: onReplyInThread != null,
      canTranscribe: _MessageAudioTranscriptionRepository.isSupported,
    );
    AnchoredMenuAction<Object> entry(MessageMenuAction action) {
      final (icon, label) = switch (action) {
        MessageMenuAction.reply => (
          Icons.reply_rounded,
          l10n.messageActionReply,
        ),
        MessageMenuAction.replyInThread => (
          Icons.forum_outlined,
          l10n.messageActionReplyInThread,
        ),
        MessageMenuAction.edit => (Icons.edit_outlined, l10n.edit),
        MessageMenuAction.copy => (Icons.copy_outlined, l10n.messageActionCopy),
        MessageMenuAction.forward => (
          Icons.forward_outlined,
          l10n.messageActionForward,
        ),
        MessageMenuAction.addToMyStickers => (
          Icons.bookmark_add_outlined,
          l10n.messageActionAddToStickers,
        ),
        MessageMenuAction.transcribeAudio => (
          Icons.record_voice_over_outlined,
          l10n.messageActionTranscribe,
        ),
        MessageMenuAction.delete => (
          Icons.delete_outline,
          l10n.messageActionDelete,
        ),
        MessageMenuAction.selectText => (
          Icons.text_fields_rounded,
          l10n.messageActionSelectText,
        ),
        MessageMenuAction.select => (
          Icons.check_circle_outline,
          l10n.messageActionSelect,
        ),
        MessageMenuAction.pin => (
          Icons.push_pin_outlined,
          l10n.messageActionPin,
        ),
        MessageMenuAction.unpin => (
          Icons.push_pin_rounded,
          l10n.messageActionUnpin,
        ),
        MessageMenuAction.report => (
          Icons.flag_outlined,
          l10n.messageActionReport,
        ),
      };
      return AnchoredMenuAction<Object>(
        value: action,
        icon: icon,
        label: label,
        destructive:
            action == MessageMenuAction.delete ||
            action == MessageMenuAction.report,
      );
    }

    return showAnchoredContextMenu<Object>(
      context: context,
      anchorRect: _bubbleRect(context, position),
      pointerPosition: fromPointer ? position : null,
      alignEnd: message.isMe,
      reactionBar: message.eventId != null && !message.isSystem
          ? _QuickReactionMenuRow(
              skinTone:
                  AppSettingsScope.maybeRead(context)?.emojiSkinTone ??
                  EmojiSkinTone.none,
              isReactionPending: _isReactionPending,
            )
          : null,
      actions: actions.primary.map(entry).toList(),
      moreActions: actions.more.map(entry).toList(),
      moreLabel: l10n.messageActionMore,
    );
  }

  Future<void> _confirmAndReportMessage(BuildContext context) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }

    final l10n = context.l10n;
    final reasonController = TextEditingController();
    final shouldReport = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.messageReportTitle),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.messageReportExplanation),
              const SizedBox(height: 16),
              TextField(
                controller: reasonController,
                autofocus: true,
                maxLength: 500,
                maxLines: 4,
                decoration: InputDecoration(
                  labelText: l10n.messageReportReasonLabel,
                  hintText: l10n.messageReportReasonHint,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.messageReportConfirm),
          ),
        ],
      ),
    );
    final reason = reasonController.text.trim();
    reasonController.dispose();
    if (shouldReport != true || !context.mounted) {
      return;
    }

    HubException? error;
    try {
      await Hub.reportMessage(
        roomId: roomId,
        eventId: eventId,
        reason: reason.isEmpty ? null : reason,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (!context.mounted) {
      return;
    }
    if (error != null) {
      showHubErrorSnackBar(
        context,
        context.l10n.messageReportFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.l10n.messageReported)));
  }

  Future<void> _showTextSelectionSheet(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            24,
            0,
            24,
            20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        context.l10n.messageActionSelectText,
                        style: Theme.of(sheetContext).textTheme.titleMedium,
                      ),
                    ),
                    IconButton(
                      tooltip: context.l10n.messageCopyEntire,
                      onPressed: () async {
                        Navigator.pop(sheetContext);
                        await _copyMessageBody(context);
                      },
                      icon: const Icon(Icons.copy_all_outlined),
                    ),
                  ],
                ),
                Text(
                  context.l10n.messageSelectTextHint,
                  style: Theme.of(sheetContext).textTheme.bodySmall
                      ?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                Flexible(
                  child: SingleChildScrollView(
                    child: SelectableText(
                      message.body,
                      style: Theme.of(sheetContext).textTheme.bodyLarge,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<Object?> _showEmojiPickerContextMenu(
    BuildContext context,
    Offset position,
  ) {
    return showPopDialogMenu<Object>(
      context: context,
      position: _menuPosition(position),
      constraints: const BoxConstraints(minWidth: 336, maxWidth: 420),
      padding: EdgeInsets.zero,
      items: [
        _PlainPopupMenuEntry(
          height: 460,
          padding: EdgeInsets.zero,
          child: _EmojiPickerMenu(
            roomId: roomId,
            isReactionPending: _isReactionPending,
          ),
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

  void _toggleReaction(String key, {String? shortcode}) {
    final eventId = message.eventId;
    if (eventId == null || message.isSystem || _isReactionPending(key)) {
      return;
    }
    onToggleReaction(eventId, key.trim(), shortcode: shortcode);
  }

  bool _isReactionPending(String emoji) {
    final eventId = message.eventId;
    if (eventId == null) {
      return false;
    }
    return isReactionTogglePending(eventId, emoji);
  }

  BorderRadius _bubbleRadius() {
    const radius = Radius.circular(18);
    return const BorderRadius.all(radius);
  }
}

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

const List<String> _quickReactionEmojis = ['👍', '❤️', '😂', '😮', '😢', '🙏'];

/// The quick reaction pill of the message context menu. Pops the picked
/// emoji, or [_ReactionBarAction.moreEmoji] to open the full picker.
class _QuickReactionMenuRow extends StatelessWidget {
  final EmojiSkinTone skinTone;
  final bool Function(String emoji) isReactionPending;

  static const _buttonSize = 36.0;

  const _QuickReactionMenuRow({
    required this.skinTone,
    required this.isReactionPending,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        for (final emoji in _quickReactionEmojis.map(
          (emoji) => EmojiCatalog.entry(emoji)?.withSkinTone(skinTone) ?? emoji,
        ))
          EmojiButton(
            emoji: emoji,
            size: _buttonSize,
            enabled: !isReactionPending(emoji),
            onPressed: () => Navigator.of(context).pop(emoji),
          ),
        IconButton(
          tooltip: context.l10n.messageMoreEmojis,
          iconSize: 20,
          constraints: const BoxConstraints.tightFor(
            width: _buttonSize,
            height: _buttonSize,
          ),
          padding: EdgeInsets.zero,
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: const Icon(Icons.add_reaction_outlined),
          onPressed: () =>
              Navigator.of(context).pop(_ReactionBarAction.moreEmoji),
        ),
      ],
    );
  }
}

/// Reaction picker with the user's own emoji, a tab of custom emoji from
/// the available image packs, and the Unicode emoji groups. Pops the picked
/// emoji or [ImagePackImage].
class _EmojiPickerMenu extends StatelessWidget {
  final String roomId;
  final bool Function(String emoji) isReactionPending;

  const _EmojiPickerMenu({
    required this.roomId,
    required this.isReactionPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final settings = AppSettingsScope.maybeOf(context);
    return SizedBox(
      width: 380,
      height: 460,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 0),
            child: Row(
              children: [
                Icon(Icons.add_reaction_outlined, color: colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    context.l10n.messageReactWithEmoji,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: EmojiPicker(
              customEmoji: settings?.customEmoji,
              skinTone: settings?.emojiSkinTone ?? EmojiSkinTone.none,
              isEnabled: (emoji) => !isReactionPending(emoji),
              onSelected: (emoji) => Navigator.of(context).pop(emoji),
              extraTab: EmojiPickerTab(
                icon: Icons.image_outlined,
                label: context.l10n.messageCustomEmojiTab,
                child: _ReactionEmoticonPicker(
                  roomId: roomId,
                  isReactionPending: isReactionPending,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MessageReactionChips extends StatelessWidget {
  final List<ChatMessageReaction> reactions;
  final double chatFontScale;
  final WrapAlignment alignment;
  final bool Function(String emoji) isReactionPending;
  final void Function(String key, {String? shortcode}) onReact;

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

/// A reaction and its count; emoji reactions can be kept in "My emoji"
/// from a long press or right click, e.g. to react with a flag later.
class _MessageReactionChip extends StatelessWidget {
  static const double _maxReactionKeyWidth = 96;

  /// Matches the line height of a 14 pt emoji so mixed chips line up.
  static const double _imageReactionHeight = 18;

  final ChatMessageReaction reaction;
  final double chatFontScale;
  final bool isPending;
  final void Function(String key, {String? shortcode}) onReact;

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
    final keyStyle = _scaledChatTextStyle(
      const TextStyle(fontSize: 14),
      chatFontScale,
    );
    final emoji = reaction.isImage ? null : EmojiCatalog.qualify(reaction.key);
    final customEmoji = emoji == null
        ? null
        : AppSettingsScope.maybeRead(context)?.customEmoji;

    return AnimatedOpacity(
      duration: const Duration(milliseconds: 140),
      opacity: isPending ? 0.62 : 1,
      child: Material(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: isPending
              ? null
              : () => onReact(reaction.key, shortcode: reaction.shortcode),
          onLongPress: customEmoji == null
              ? null
              : () => _showMenu(context, customEmoji, null),
          onSecondaryTapUp: customEmoji == null
              ? null
              : (details) =>
                    _showMenu(context, customEmoji, details.globalPosition),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: _maxReactionKeyWidth,
                  ),
                  child: reaction.isImage
                      ? _ImageReactionKey(
                          reaction: reaction,
                          height: _imageReactionHeight * chatFontScale,
                          fallbackStyle: keyStyle,
                        )
                      : EmojiText(
                          reaction.key,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: keyStyle,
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

  Future<void> _showMenu(
    BuildContext context,
    CustomEmojiController customEmoji,
    Offset? pointer,
  ) async {
    final l10n = context.l10n;
    final emoji = EmojiCatalog.qualify(reaction.key)!;
    final box = context.findRenderObject()! as RenderBox;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final anchor = pointer != null
        ? pointer & Size.zero
        : box.localToGlobal(Offset.zero) & box.size;
    final isAdded = customEmoji.contains(emoji);
    final add = await showPopDialogMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(anchor, Offset.zero & overlay.size),
      items: [
        PopDialogMenuItem(
          value: true,
          icon: isAdded ? Icons.star : Icons.star_outline,
          label: isAdded
              ? l10n.customEmojiAlreadyMine
              : customEmoji.isFull
              ? l10n.customEmojiFull(CustomEmojiController.maxCount)
              : l10n.customEmojiAddToMine,
          enabled: !isAdded && !customEmoji.isFull,
        ),
      ],
    );
    if (add ?? false) {
      customEmoji.add([CustomEmoji(emoji)]);
    }
  }
}

/// A custom image reaction (MSC4027), named by its shortcode in the tooltip
/// and shown as that text until the image is available.
class _ImageReactionKey extends StatelessWidget {
  final ChatMessageReaction reaction;
  final double height;
  final TextStyle fallbackStyle;

  const _ImageReactionKey({
    required this.reaction,
    required this.height,
    required this.fallbackStyle,
  });

  @override
  Widget build(BuildContext context) {
    final label = reaction.label(context.l10n);
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: MxcImage(
        url: reaction.key,
        height: height,
        original: true,
        semanticLabel: label,
        fallback: reaction.shortcode == null
            ? null
            : Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: fallbackStyle,
              ),
      ),
    );
  }
}

@visibleForTesting
Widget messageReactionChipsForTesting({
  required List<ChatMessageReaction> reactions,
  required void Function(String key, {String? shortcode}) onReact,
}) {
  return _MessageReactionChips(
    reactions: reactions,
    chatFontScale: 1,
    alignment: WrapAlignment.start,
    isReactionPending: (_) => false,
    onReact: onReact,
  );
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

@visibleForTesting
Widget quickReactionMenuRowForTesting({required EmojiSkinTone skinTone}) =>
    _QuickReactionMenuRow(skinTone: skinTone, isReactionPending: (_) => false);

@visibleForTesting
Widget sendStatusSlotForTesting({
  required ChatMessageSendState state,
  required VoidCallback onTapUnsent,
}) => _SendStatusSlot(state: state, onTapUnsent: onTapUnsent);

@visibleForTesting
Widget videoMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
}) => _VideoMessageContent(
  roomId: roomId,
  message: message,
  size: _HistoryExtentEstimator.videoPreviewSize(message, 320),
  bodyStyle: const TextStyle(),
);

@visibleForTesting
Widget audioMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
}) => _AudioMessageContent(
  roomId: roomId,
  message: message,
  bodyStyle: const TextStyle(),
);

/// Forgets every voice message's file and starts over with a new player, so
/// each test starts from nothing; [resolveProblem] stands in for asking
/// GStreamer. Call it outside a test's fake clock, e.g. in `setUp`.
@visibleForTesting
Future<void> resetVoicePlaybackForTesting({
  PlaybackProblemResolver resolveProblem = PlaybackProblem.forFile,
}) async {
  _MessageAudioRepository.instance.clear();
  final previous = _MessageAudioPlaybackController.instance;
  previous.stop();
  _MessageAudioPlaybackController.instance = _MessageAudioPlaybackController._()
    ..resolveProblem = resolveProblem;
  // The old player may be waiting on a test clock that no longer runs, so
  // its disposal is not awaited.
  unawaited(previous._player.dispose());
}

@visibleForTesting
Widget uploadProgressCaptionForTesting({required String transactionId}) =>
    _UploadProgressCaption(transactionId: transactionId);

/// Sits to the left of an outgoing bubble while the message is a local echo:
/// a spinner while sending, a quiet clock while the room's send queue is
/// paused, an error icon after failure. Nothing is rendered once the server
/// acknowledges the event.
class _SendStatusSlot extends StatelessWidget {
  static const double _width = 20;
  static const double _gap = 6;

  final ChatMessageSendState state;
  final VoidCallback onTapUnsent;

  const _SendStatusSlot({required this.state, required this.onTapUnsent});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final indicator = switch (state) {
      ChatMessageSendState.sending => Semantics(
        key: const ValueKey(ChatMessageSendState.sending),
        label: context.l10n.messageSending,
        child: SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(
            strokeWidth: 1.6,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      ChatMessageSendState.waiting => Semantics(
        key: const ValueKey(ChatMessageSendState.waiting),
        button: true,
        label: context.l10n.messageWaitingToSendShowOptions,
        child: GestureDetector(
          onTap: onTapUnsent,
          child: Icon(
            Icons.schedule_rounded,
            size: 16,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      ChatMessageSendState.failed => Semantics(
        key: const ValueKey(ChatMessageSendState.failed),
        button: true,
        label: context.l10n.messageNotDeliveredShowOptions,
        child: GestureDetector(
          onTap: onTapUnsent,
          child: Icon(Icons.error_rounded, size: 20, color: colorScheme.error),
        ),
      ),
    };
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: _gap),
      child: SizedBox(
        width: _width,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          transitionBuilder: (child, animation) => ScaleTransition(
            scale: animation,
            child: FadeTransition(opacity: animation, child: child),
          ),
          child: indicator,
        ),
      ),
    );
  }
}

/// How the attachment of an outgoing local echo is uploading, with a button
/// to stop it. It reads the transfer from [TransferStore], so it picks up
/// where it was after the room is left and opened again.
class _UploadProgressCaption extends StatelessWidget {
  final String transactionId;

  const _UploadProgressCaption({required this.transactionId});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Transfer?>(
      valueListenable: TransferStore.instance.watchUpload(transactionId),
      builder: (context, transfer, _) {
        if (transfer == null || !transfer.isPending) {
          return const SizedBox.shrink();
        }
        final theme = Theme.of(context);
        return Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      transferStatusLabel(context.l10n, transfer),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    if (transfer.isActive)
                      SizedBox(
                        width: 160,
                        child: TransferProgressBar(transfer: transfer),
                      ),
                  ],
                ),
              ),
              TransferActionButton(
                transfer: transfer,
                color: theme.colorScheme.onSurfaceVariant,
                onCancel: () => unawaited(_cancel(transfer.id)),
                onRetry: () => unawaited(_retry(transfer.id)),
              ),
            ],
          ),
        );
      },
    );
  }

  static Future<void> _cancel(String id) async {
    try {
      await TransferStore.instance.cancel(id);
    } on HubException {
      // It already ended; its final state arrives as an event.
    }
  }

  static Future<void> _retry(String id) async {
    try {
      await TransferStore.instance.retry(id);
    } on HubException {
      // The message stays marked unsent and offers its own retry.
    }
  }
}

class _SendFailedCaption extends StatelessWidget {
  final VoidCallback onTap;

  const _SendFailedCaption({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Text(
          context.l10n.messageNotDeliveredTapToRetry,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      ),
    );
  }
}

class _DeleteMessageDialog extends StatelessWidget {
  final int count;

  const _DeleteMessageDialog({this.count = 1});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.messageDeleteTitle(count)),
      content: Text(l10n.messageDeleteExplanation(count)),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.delete),
        ),
      ],
    );
  }
}

enum _UnsentMessageAction { retry, discard }

class _UnsentMessageActionsSheet extends StatelessWidget {
  final ValueChanged<_UnsentMessageAction> onSelected;

  const _UnsentMessageActionsSheet({required this.onSelected});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.refresh_rounded),
            title: Text(context.l10n.retry),
            onTap: () => onSelected(_UnsentMessageAction.retry),
          ),
          ListTile(
            leading: Icon(
              Icons.delete_outline_rounded,
              color: colorScheme.error,
            ),
            title: Text(
              context.l10n.delete,
              style: TextStyle(color: colorScheme.error),
            ),
            onTap: () => onSelected(_UnsentMessageAction.discard),
          ),
        ],
      ),
    );
  }
}

class _ReadReceiptIndicator extends StatelessWidget {
  static const double _avatarDiameter = 18;
  static const double _avatarOverlap = 5;
  static const int _visibleAvatarCount = 3;

  final String roomId;
  final List<_ReadReceiptUser> readers;
  final VoidCallback onTap;

  const _ReadReceiptIndicator({
    required this.roomId,
    required this.readers,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final visibleCount = math.min(readers.length, _visibleAvatarCount);
    final hiddenCount = readers.length - visibleCount;
    final circleCount = visibleCount + (hiddenCount > 0 ? 1 : 0);
    final stackWidth =
        _avatarDiameter +
        math.max(0, circleCount - 1) * (_avatarDiameter - _avatarOverlap);
    return Semantics(
      button: true,
      label: context.l10n.messageReadIndicator(readers.length),
      child: Tooltip(
        message: readers.map((reader) => reader.displayName).join(', '),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: SizedBox(
            height: 20,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: stackWidth,
                  height: _avatarDiameter,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      for (var index = 0; index < visibleCount; index++)
                        PositionedDirectional(
                          key: ValueKey(readers[index].userId),
                          start: index * (_avatarDiameter - _avatarOverlap),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colorScheme.surface,
                                width: 1,
                              ),
                            ),
                            child: Avatar(
                              name: readers[index].displayName,
                              avatarUrl: readers[index].avatarUrl,
                              roomId: roomId,
                              radius: 8,
                            ),
                          ),
                        ),
                      if (hiddenCount > 0)
                        PositionedDirectional(
                          start:
                              visibleCount * (_avatarDiameter - _avatarOverlap),
                          child: Container(
                            width: _avatarDiameter,
                            height: _avatarDiameter,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: colorScheme.surfaceContainerHighest,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colorScheme.surface,
                                width: 1,
                              ),
                            ),
                            child: Text(
                              '+$hiddenCount',
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                    fontSize: 8,
                                    height: 1,
                                  ),
                            ),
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

/// The bottom line of a bubble: send time plus an edited marker. On image-only
/// bubbles it is drawn as a scrim pill over the picture.
class _MessageBubbleFooter extends StatelessWidget {
  /// Vertical gap when the footer gets its own row below the content.
  static const double topGap = 4;

  /// Horizontal gap between the last character of the body and the footer
  /// when they share a line.
  static const double inlineGap = 10;
  static const double _iconGap = 3;

  final ChatMessage message;
  final bool isMe;
  final TextStyle style;
  final bool overlaysImage;

  const _MessageBubbleFooter({
    required this.message,
    required this.isMe,
    required this.style,
    required this.overlaysImage,
  });

  /// Whether the bubble ends with a body paragraph the footer can share a
  /// line with. Tables and polls have no free trailing space to borrow.
  static bool canInlineWithBody(ChatMessage message) {
    if (message.hasPoll || message.isSticker || message.body.isEmpty) {
      return false;
    }
    final formattedBody = message.formattedBody;
    return formattedBody == null ||
        !_MessageDocumentCache.instance.obtain(formattedBody).hasTables;
  }

  static double _iconSize(TextStyle style) => (style.fontSize ?? 11) + 1;

  static double measureWidth({
    required ChatMessage message,
    required TextStyle style,
    required TextScaler textScaler,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: formatMessageTime(message.timestamp), style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final timeWidth = painter.width;
    painter.dispose();
    final iconCount = (message.isEdited ? 1 : 0) + (message.isPinned ? 1 : 0);
    return timeWidth +
        iconCount * (textScaler.scale(_iconSize(style)) + _iconGap);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = overlaysImage
        ? Colors.white
        : isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.78)
        : colorScheme.onSurfaceVariant;
    final iconSize = MediaQuery.textScalerOf(context).scale(_iconSize(style));
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (message.isPinned) ...[
          Tooltip(
            message: context.l10n.messagePinned,
            child: Icon(Icons.push_pin, size: iconSize, color: foreground),
          ),
          const SizedBox(width: _iconGap),
        ],
        if (message.isEdited) ...[
          Tooltip(
            message: context.l10n.messageEdited,
            child: Icon(Icons.edit_rounded, size: iconSize, color: foreground),
          ),
          const SizedBox(width: _iconGap),
        ],
        Text(
          formatMessageTime(message.timestamp),
          style: style.copyWith(color: foreground),
          maxLines: 1,
        ),
      ],
    );

    if (!overlaysImage) {
      return content;
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        child: content,
      ),
    );
  }
}

/// Shrink-wraps the first child and places the second flush with the trailing
/// edge beneath it, so a footer can right-align without stretching the bubble
/// to its maximum width or requiring intrinsic sizing of the content.
class _ContentWithTrailingFooter extends MultiChildRenderObjectWidget {
  final double gap;
  final TextDirection textDirection;

  const _ContentWithTrailingFooter({
    required this.gap,
    required this.textDirection,
    required super.children,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderContentWithTrailingFooter(gap, textDirection);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderContentWithTrailingFooter renderObject,
  ) {
    renderObject
      ..gap = gap
      ..textDirection = textDirection;
  }
}

class _TrailingFooterParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderContentWithTrailingFooter extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _TrailingFooterParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _TrailingFooterParentData> {
  double _gap;
  TextDirection _textDirection;

  _RenderContentWithTrailingFooter(this._gap, this._textDirection);

  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _TrailingFooterParentData) {
      child.parentData = _TrailingFooterParentData();
    }
  }

  @override
  void performLayout() {
    final content = firstChild;
    final footer = content == null ? null : childAfter(content);
    if (content == null || footer == null) {
      size = constraints.smallest;
      return;
    }

    final loose = constraints.loosen();
    content.layout(loose, parentUsesSize: true);
    footer.layout(loose, parentUsesSize: true);

    final width = math.max(content.size.width, footer.size.width);
    final height = content.size.height + _gap + footer.size.height;
    size = constraints.constrain(Size(width, height));

    final footerLeft = _textDirection == TextDirection.ltr
        ? size.width - footer.size.width
        : 0.0;
    final contentLeft = _textDirection == TextDirection.ltr
        ? 0.0
        : size.width - content.size.width;
    (content.parentData! as _TrailingFooterParentData).offset = Offset(
      contentLeft,
      0,
    );
    (footer.parentData! as _TrailingFooterParentData).offset = Offset(
      footerLeft,
      content.size.height + _gap,
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    return _maxOverChildren((child) => child.getMinIntrinsicWidth(height));
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    return _maxOverChildren((child) => child.getMaxIntrinsicWidth(height));
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    return _sumOverChildren((child) => child.getMinIntrinsicHeight(width));
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    return _sumOverChildren((child) => child.getMaxIntrinsicHeight(width));
  }

  double _maxOverChildren(double Function(RenderBox child) measure) {
    var result = 0.0;
    var child = firstChild;
    while (child != null) {
      result = math.max(result, measure(child));
      child = childAfter(child);
    }
    return result;
  }

  double _sumOverChildren(double Function(RenderBox child) measure) {
    var result = 0.0;
    var child = firstChild;
    while (child != null) {
      if (child != firstChild) result += _gap;
      result += measure(child);
      child = childAfter(child);
    }
    return result;
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }
}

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
        ? fetched.preview.describe(l10n)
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
    final previewColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.82)
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      label: l10n.messageJumpToReplied,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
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
          ),
        ),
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
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _ImageMessageContent({
    required this.roomId,
    required this.message,
    required this.imageSize,
    required this.imageBorderRadius,
    required this.bodyStyle,
    required this.onOpenImage,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.bodyTrailingInset,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: imageBorderRadius,
          child: _MediaSpoilerCover(
            messageId: message.id,
            isSpoiler: message.isSpoiler,
            reason: message.spoilerReason,
            child: MessageImagePreview(
              roomId: roomId,
              imageSource: message.imageSource!,
              imageThumbnailSource: message.imageThumbnailSource,
              blurhash: message.imageBlurhash,
              width: imageSize.width,
              height: imageSize.height,
              borderRadius: imageBorderRadius,
              isSticker: message.isSticker,
              semanticLabel: message.isSticker ? message.body : null,
              onTap: message.isSticker ? null : () => onOpenImage(message),
            ),
          ),
        ),
        if (message.body.isNotEmpty && !message.isSticker) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
          ),
        ],
      ],
    );
  }
}

/// A video's still frame with its length, a play button that opens the
/// player and a download button that saves the file either way.
class _VideoMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final Size size;
  final TextStyle bodyStyle;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _VideoMessageContent({
    required this.roomId,
    required this.message,
    required this.size,
    required this.bodyStyle,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.bodyTrailingInset,
  });

  void _open(BuildContext context) {
    final video = message.video;
    final source = message.fileSource;
    if (video == null || source == null) {
      return;
    }
    _MessageAudioPlaybackController.instance.stop();
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => VideoPlayerPage(
            video: PlayableVideo(
              roomId: roomId,
              source: source,
              fileName: safeFileName(message.fileName),
              mimeType: message.fileMimeType,
              size: message.fileSize,
              thumbnailSource: video.thumbnailSource,
              blurhash: video.blurhash,
              aspectRatio: video.aspectRatio,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final video = message.video!;
    final fileName = safeFileName(message.fileName);
    const borderRadius = BorderRadius.all(Radius.circular(12));
    final overlayForeground = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final overlayBackground = colorScheme.scrim.withValues(alpha: 0.55);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: borderRadius,
          child: _MediaSpoilerCover(
            messageId: message.id,
            isSpoiler: message.isSpoiler,
            reason: message.spoilerReason,
            child: SizedBox(
              width: size.width,
              height: size.height,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  VideoThumbnail(
                    roomId: roomId,
                    thumbnailSource: video.thumbnailSource,
                    blurhash: video.blurhash,
                    width: size.width,
                    height: size.height,
                    borderRadius: borderRadius,
                  ),
                  Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      onTap: () => _open(context),
                      child: Semantics(
                        button: true,
                        label: context.l10n.messageVideoPlay(fileName),
                        child: Center(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: overlayBackground,
                              shape: BoxShape.circle,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Icon(
                                Icons.play_arrow_rounded,
                                size: 32,
                                color: overlayForeground,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (video.duration case final duration?)
                    PositionedDirectional(
                      start: 8,
                      bottom: 8,
                      child: IgnorePointer(
                        child: _VideoDurationLabel(
                          duration: duration,
                          foreground: overlayForeground,
                          background: overlayBackground,
                        ),
                      ),
                    ),
                  PositionedDirectional(
                    top: 4,
                    end: 4,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: overlayBackground,
                        shape: BoxShape.circle,
                      ),
                      child: _MediaDownloadButton(
                        roomId: roomId,
                        source: message.fileSource!,
                        fileName: message.fileName,
                        mimeType: message.fileMimeType,
                        size: message.fileSize,
                        color: overlayForeground,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
          ),
        ],
      ],
    );
  }
}

class _VideoDurationLabel extends StatelessWidget {
  final Duration duration;
  final Color foreground;
  final Color background;

  const _VideoDurationLabel({
    required this.duration,
    required this.foreground,
    required this.background,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          formatMediaDuration(duration),
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: foreground,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

class _AudioMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final TextStyle bodyStyle;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _AudioMessageContent({
    required this.roomId,
    required this.message,
    required this.bodyStyle,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.bodyTrailingInset,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _MessageAudioPlayer(
          roomId: roomId,
          message: message,
          trailing: _MediaDownloadButton(
            roomId: roomId,
            source: message.audioSource!,
            fileName: message.audioFileName,
            mimeType: message.audioMimeType,
            size: message.audioSize,
            color: message.isMe
                ? Theme.of(context).colorScheme.onPrimary
                : Theme.of(context).colorScheme.primary,
          ),
        ),
        _AudioTranscriptionContent(roomId: roomId, message: message),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
          ),
        ],
      ],
    );
  }
}

class _AudioTranscriptionContent extends StatefulWidget {
  final String roomId;
  final ChatMessage message;

  const _AudioTranscriptionContent({
    required this.roomId,
    required this.message,
  });

  @override
  State<_AudioTranscriptionContent> createState() =>
      _AudioTranscriptionContentState();
}

class _AudioTranscriptionContentState
    extends State<_AudioTranscriptionContent> {
  static final _MessageAudioTranscriptionRepository _repository =
      _MessageAudioTranscriptionRepository.instance;

  _MessageAudioSubscription? _subscription;
  String? _activeKey;
  _AudioTranscriptionSnapshot _snapshot = _AudioTranscriptionSnapshot.idle;

  @override
  void initState() {
    super.initState();
    _syncSubscription();
  }

  @override
  void didUpdateWidget(covariant _AudioTranscriptionContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.message.audioSource != widget.message.audioSource) {
      _syncSubscription();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _syncSubscription() {
    final audioSource = widget.message.audioSource;
    if (audioSource == null) {
      return;
    }

    final key = _MessageAudioRepository.instance.buildKey(
      widget.roomId,
      audioSource,
    );
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleTranscriptionChanged);
    }
    _snapshot = _repository.snapshotFor(key);
  }

  void _handleTranscriptionChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncSubscription);
  }

  @override
  Widget build(BuildContext context) {
    if (_snapshot.status == _AudioTranscriptionStatus.idle) {
      return const SizedBox.shrink();
    }

    final colorScheme = Theme.of(context).colorScheme;
    final isMe = widget.message.isMe;
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.onSurface;
    final subtleForeground = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.76)
        : colorScheme.onSurfaceVariant;
    final dividerColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.18)
        : colorScheme.outlineVariant.withValues(alpha: 0.72);
    final isLoading = _snapshot.status == _AudioTranscriptionStatus.loading;
    final isError = _snapshot.status == _AudioTranscriptionStatus.error;
    final body = _snapshot.text ?? _snapshot.message(context.l10n) ?? '';

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: AnimatedSize(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 224, maxWidth: 320),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Divider(height: 1, thickness: 1, color: dividerColor),
              const SizedBox(height: 9),
              Row(
                children: [
                  if (isLoading)
                    SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: subtleForeground,
                      ),
                    )
                  else
                    Icon(
                      isError
                          ? Icons.info_outline_rounded
                          : Icons.auto_awesome_rounded,
                      size: 16,
                      color: subtleForeground,
                    ),
                  const SizedBox(width: 6),
                  Text(
                    isError
                        ? context.l10n.transcriptionUnavailable
                        : context.l10n.transcriptionTitle,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: subtleForeground,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SelectableText(
                body,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: foreground, height: 1.35),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageAudioPlayer extends StatefulWidget {
  final String roomId;
  final ChatMessage message;

  /// Shown beside the player, above any explanation of why it cannot play.
  final Widget? trailing;

  const _MessageAudioPlayer({
    required this.roomId,
    required this.message,
    this.trailing,
  });

  @override
  State<_MessageAudioPlayer> createState() => _MessageAudioPlayerState();
}

class _MessageAudioPlayerState extends State<_MessageAudioPlayer> {
  static final _MessageAudioRepository _repository =
      _MessageAudioRepository.instance;
  static _MessageAudioPlaybackController get _playback =>
      _MessageAudioPlaybackController.instance;

  _MessageAudioSubscription? _subscription;
  String? _activeKey;
  String? _path;
  bool _isPending = false;
  bool _isUnavailable = false;

  @override
  void initState() {
    super.initState();
    _syncAudioRequest();
  }

  @override
  void didUpdateWidget(covariant _MessageAudioPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.message.audioSource != widget.message.audioSource) {
      _syncAudioRequest();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _syncAudioRequest() {
    final audioSource = widget.message.audioSource;
    if (audioSource == null) {
      return;
    }

    final key = _repository.buildKey(widget.roomId, audioSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleAudioChanged);
    }

    _path = _repository.cachedPathFor(key);
    _isPending = _repository.isPending(key);
    _isUnavailable = _repository.isUnavailable(key);
    if (_isUnavailable) {
      _playback.markLoadFailed(key);
    }
    if (_path != null && _playback.shouldAutoplay(key)) {
      unawaited(_playCachedFile(key));
    }
  }

  void _handleAudioChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncAudioRequest);
  }

  Future<void> _togglePlayback() async {
    final audioSource = widget.message.audioSource;
    if (audioSource == null) {
      return;
    }

    final key = _repository.buildKey(widget.roomId, audioSource);
    if (_repository.cachedPathFor(key) != null) {
      await _playCachedFile(key);
      return;
    }

    _playback.requestPlaybackWhenReady(key);
    _repository.request(roomId: widget.roomId, message: widget.message);
    setState(_syncAudioRequest);
  }

  /// Asks for the copy again even right after it was fetched, as only that
  /// leases it to the player.
  Future<void> _playCachedFile(String key) {
    final path = _repository.cachedPathFor(key);
    if (path == null) {
      return Future.value();
    }
    final roomId = widget.roomId;
    final message = widget.message;
    return _playback.playFile(
      key: key,
      path: path,
      fallbackDuration: message.audioDuration,
      leaseFile: () => _repository.lease(roomId: roomId, message: message),
      onFailed: () => _repository.forget(key),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_AudioPlaybackSnapshot>(
      valueListenable: _playback.snapshot,
      builder: (context, snapshot, _) {
        final key = _activeKey;
        final isActive = key != null && snapshot.activeKey == key;
        final position = isActive ? snapshot.position : Duration.zero;
        final duration = isActive
            ? snapshot.duration ?? widget.message.audioDuration
            : widget.message.audioDuration;
        final bufferedPosition = isActive
            ? snapshot.bufferedPosition
            : (_path == null ? Duration.zero : duration ?? Duration.zero);
        final isLoading =
            (isActive && snapshot.isLoading) || (_path == null && _isPending);
        final hasError = _isUnavailable || (isActive && snapshot.error != null);

        final problem = isActive ? snapshot.problem : null;
        final surface = _AudioPlayerSurface(
          message: widget.message,
          isActive: isActive,
          isPlaying: isActive && snapshot.playing,
          isLoading: isLoading,
          hasError: hasError,
          position: position,
          bufferedPosition: bufferedPosition,
          duration: duration,
          onTogglePlayback: _togglePlayback,
          onSeek: key == null
              ? null
              : (position) => _playback.seek(key, position),
        );
        final trailing = widget.trailing;
        final player = trailing == null
            ? surface
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(child: surface),
                  trailing,
                ],
              );
        if (problem == null || problem is MediaNotPlayable) {
          return player;
        }
        final colorScheme = Theme.of(context).colorScheme;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            player,
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: PlaybackProblemView(
                problem: problem,
                compact: true,
                color: widget.message.isMe
                    ? colorScheme.onPrimary
                    : colorScheme.onSurface,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _AudioPlayerSurface extends StatelessWidget {
  final ChatMessage message;
  final bool isActive;
  final bool isPlaying;
  final bool isLoading;
  final bool hasError;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final VoidCallback onTogglePlayback;
  final ValueChanged<Duration>? onSeek;

  const _AudioPlayerSurface({
    required this.message,
    required this.isActive,
    required this.isPlaying,
    required this.isLoading,
    required this.hasError,
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.onTogglePlayback,
    required this.onSeek,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.primary;
    final subtleForeground = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.76)
        : colorScheme.onSurfaceVariant;
    final trackColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.22)
        : colorScheme.primary.withValues(alpha: 0.18);
    final bufferedColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.36)
        : colorScheme.primary.withValues(alpha: 0.32);
    final buttonColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.16)
        : colorScheme.primaryContainer;

    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 224, maxWidth: 320),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: buttonColor,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: hasError ? null : onTogglePlayback,
              child: SizedBox(
                width: 42,
                height: 42,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 160),
                  // Loading can flip back to an icon that has not faded
                  // out yet; two children with one key would break the
                  // stack, so only the newest of each is kept.
                  layoutBuilder: (current, previous) => Stack(
                    alignment: Alignment.center,
                    children: {
                      for (final child in [...previous, ?current])
                        child.key: child,
                    }.values.toList(),
                  ),
                  child: isLoading
                      ? Padding(
                          key: const ValueKey('loading'),
                          padding: const EdgeInsets.all(11),
                          child: CircularProgressIndicator(
                            strokeWidth: 2.4,
                            color: foreground,
                          ),
                        )
                      : Icon(
                          key: ValueKey(hasError ? 'error' : isPlaying),
                          hasError
                              ? Icons.error_outline_rounded
                              : isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: foreground,
                          size: 26,
                        ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _AudioProgressSlider(
                  position: position,
                  bufferedPosition: bufferedPosition,
                  duration: duration,
                  waveformSamples: message.audioWaveform,
                  activeColor: foreground,
                  bufferedColor: bufferedColor,
                  inactiveColor: trackColor,
                  onSeek: hasError ? null : onSeek,
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Icon(
                      message.isVoiceMessage
                          ? Icons.mic_none_rounded
                          : Icons.graphic_eq_rounded,
                      size: 14,
                      color: subtleForeground,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      hasError
                          ? context.l10n.audioUnableToLoad
                          : isLoading
                          ? context.l10n.audioLoading
                          : _formatAudioTime(position, duration),
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: subtleForeground,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AudioProgressSlider extends StatefulWidget {
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final List<int> waveformSamples;
  final Color activeColor;
  final Color bufferedColor;
  final Color inactiveColor;
  final ValueChanged<Duration>? onSeek;
  final double height;

  const _AudioProgressSlider({
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.waveformSamples,
    required this.activeColor,
    required this.bufferedColor,
    required this.inactiveColor,
    required this.onSeek,
    this.height = 28,
  });

  @override
  State<_AudioProgressSlider> createState() => _AudioProgressSliderState();
}

class _AudioProgressSliderState extends State<_AudioProgressSlider> {
  double? _dragValue;

  void _updateDragValue(Offset localPosition, double width) {
    if (widget.onSeek == null || width <= 0) {
      return;
    }

    final duration = widget.duration;
    final maxMillis = duration?.inMilliseconds ?? 1;
    final safeMaxMillis = maxMillis <= 0 ? 1.0 : maxMillis.toDouble();
    final fraction = (localPosition.dx / width).clamp(0.0, 1.0).toDouble();
    setState(() => _dragValue = fraction * safeMaxMillis);
  }

  void _commitDragValue() {
    final value = _dragValue;
    if (widget.onSeek == null || value == null) {
      return;
    }

    setState(() => _dragValue = null);
    widget.onSeek!(Duration(milliseconds: value.round()));
  }

  @override
  Widget build(BuildContext context) {
    final duration = widget.duration;
    final maxMillis = duration?.inMilliseconds ?? 1;
    final safeMaxMillis = maxMillis <= 0 ? 1.0 : maxMillis.toDouble();
    final positionMillis =
        (_dragValue ?? widget.position.inMilliseconds.toDouble())
            .clamp(0.0, safeMaxMillis)
            .toDouble();
    final progressFraction = positionMillis / safeMaxMillis;
    final bufferedFraction =
        widget.bufferedPosition.inMilliseconds.clamp(0, safeMaxMillis.toInt()) /
        safeMaxMillis;
    final canSeek = widget.onSeek != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 0.0;

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: canSeek
              ? (details) {
                  _updateDragValue(details.localPosition, width);
                  _commitDragValue();
                }
              : null,
          onHorizontalDragStart: canSeek
              ? (details) => _updateDragValue(details.localPosition, width)
              : null,
          onHorizontalDragUpdate: canSeek
              ? (details) => _updateDragValue(details.localPosition, width)
              : null,
          onHorizontalDragEnd: canSeek ? (_) => _commitDragValue() : null,
          onHorizontalDragCancel: canSeek
              ? () => setState(() => _dragValue = null)
              : null,
          child: SizedBox(
            height: widget.height,
            child: CustomPaint(
              painter: _AudioWaveProgressPainter(
                progressFraction: progressFraction,
                bufferedFraction: bufferedFraction,
                waveformSamples: widget.waveformSamples,
                activeColor: widget.activeColor,
                bufferedColor: widget.bufferedColor,
                inactiveColor: widget.inactiveColor,
                enabled: canSeek,
              ),
              size: Size.infinite,
            ),
          ),
        );
      },
    );
  }
}

class _AudioWaveProgressPainter extends CustomPainter {
  final double progressFraction;
  final double bufferedFraction;
  final List<int> waveformSamples;
  final Color activeColor;
  final Color bufferedColor;
  final Color inactiveColor;
  final bool enabled;

  const _AudioWaveProgressPainter({
    required this.progressFraction,
    required this.bufferedFraction,
    required this.waveformSamples,
    required this.activeColor,
    required this.bufferedColor,
    required this.inactiveColor,
    required this.enabled,
  });

  static const double _minPillarHeight = 5;
  static const double _maxPillarHeight = 17;
  static const double _pillarWidth = 3.2;
  static const double _pillarGap = 3.6;
  static const double _thumbRadius = 5;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) {
      return;
    }

    final progress = progressFraction.clamp(0.0, 1.0).toDouble();
    final buffered = bufferedFraction.clamp(0.0, 1.0).toDouble();
    final progressX = size.width * progress;
    final bufferedX = size.width * buffered;
    final centerY = size.height / 2;
    final inactivePaint = Paint()..color = inactiveColor;
    final bufferedPaint = Paint()..color = bufferedColor;
    final activePaint = Paint()..color = activeColor;

    _drawWavePillars(canvas, size, inactivePaint, 0, size.width);
    if (bufferedX > 0) {
      _drawWavePillars(canvas, size, bufferedPaint, 0, bufferedX);
    }
    if (progressX > 0) {
      _drawWavePillars(canvas, size, activePaint, 0, progressX);
    }

    final thumbPaint = Paint()
      ..color = enabled ? activeColor : activeColor.withValues(alpha: 0.72)
      ..style = PaintingStyle.fill;
    final thumbStrokePaint = Paint()
      ..color = activeColor.withValues(alpha: 0.22)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;

    canvas.drawCircle(
      Offset(progressX, centerY),
      _thumbRadius + 2,
      thumbStrokePaint,
    );
    canvas.drawCircle(Offset(progressX, centerY), _thumbRadius, thumbPaint);
  }

  void _drawWavePillars(
    Canvas canvas,
    Size size,
    Paint paint,
    double startX,
    double endX,
  ) {
    final clippedEndX = endX.clamp(0.0, size.width).toDouble();
    if (clippedEndX <= startX) {
      return;
    }

    canvas.save();
    canvas.clipRect(Rect.fromLTRB(startX, 0, clippedEndX, size.height));

    final centerY = size.height / 2;
    final step = _pillarWidth + _pillarGap;
    final count = math.max(1, (size.width / step).ceil());
    for (var index = 0; index <= count; index++) {
      final x = count == 0 ? 0.0 : size.width * index / count;
      final normalized = size.width <= 0 ? 0.0 : x / size.width;
      final heightFactor = _heightFactorFor(normalized);
      final pillarHeight =
          _minPillarHeight +
          (_maxPillarHeight - _minPillarHeight) * heightFactor;
      final rect = Rect.fromCenter(
        center: Offset(x, centerY),
        width: _pillarWidth,
        height: pillarHeight,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(999)),
        paint,
      );
    }

    canvas.restore();
  }

  double _heightFactorFor(double normalized) {
    if (waveformSamples.isEmpty) {
      final wave = math.sin(normalized * math.pi * 5.2);
      final overtone = math.sin(normalized * math.pi * 13.0 + 0.8);
      final forwardLift = 0.16 + normalized * 0.2;
      return (0.58 + wave * 0.22 + overtone * 0.13 + forwardLift)
          .clamp(0.0, 1.0)
          .toDouble();
    }

    if (waveformSamples.length == 1) {
      return _normalizeAmplitude(waveformSamples.first);
    }

    final samplePosition = normalized * (waveformSamples.length - 1);
    final lowerIndex = samplePosition.floor();
    final upperIndex = math.min(lowerIndex + 1, waveformSamples.length - 1);
    final mix = samplePosition - lowerIndex;
    final lower = _normalizeAmplitude(waveformSamples[lowerIndex]);
    final upper = _normalizeAmplitude(waveformSamples[upperIndex]);
    return lower + (upper - lower) * mix;
  }

  double _normalizeAmplitude(int amplitude) {
    final normalized = (amplitude.clamp(0, 1024) / 1024).toDouble();
    return math.max(0.08, math.pow(normalized, 0.72).toDouble());
  }

  @override
  bool shouldRepaint(covariant _AudioWaveProgressPainter oldDelegate) {
    return oldDelegate.progressFraction != progressFraction ||
        oldDelegate.bufferedFraction != bufferedFraction ||
        oldDelegate.waveformSamples != waveformSamples ||
        oldDelegate.activeColor != activeColor ||
        oldDelegate.bufferedColor != bufferedColor ||
        oldDelegate.inactiveColor != inactiveColor ||
        oldDelegate.enabled != enabled;
  }
}

String _formatAudioTime(Duration position, Duration? duration) {
  final total = duration;
  if (total == null || total == Duration.zero) {
    return formatMediaDuration(position);
  }
  return '${formatMediaDuration(position)} / ${formatMediaDuration(total)}';
}

class _ParticipantAvatar extends StatelessWidget {
  final String roomId;
  final String name;
  final String? avatarUrl;
  final VoidCallback onTap;
  final VoidCallback onMention;

  const _ParticipantAvatar({
    required this.roomId,
    required this.name,
    required this.avatarUrl,
    required this.onTap,
    required this.onMention,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: context.l10n.messageOpenProfileOf(name),
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          onLongPress: onMention,
          onSecondaryTapDown: (details) =>
              _showAvatarContextMenu(context, details.globalPosition),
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

  Future<void> _showAvatarContextMenu(
    BuildContext context,
    Offset position,
  ) async {
    final action = await showPopDialogMenu<_AvatarAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        PopDialogMenuItem(
          value: _AvatarAction.profile,
          icon: Icons.person_outline_rounded,
          label: context.l10n.messageAvatarProfile,
        ),
        PopDialogMenuItem(
          value: _AvatarAction.mention,
          icon: Icons.alternate_email_rounded,
          label: context.l10n.messageAvatarMention,
        ),
      ],
    );
    if (action == _AvatarAction.profile) {
      onTap();
    } else if (action == _AvatarAction.mention) {
      onMention();
    }
  }
}

enum _AvatarAction { profile, mention }
