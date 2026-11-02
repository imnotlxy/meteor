part of 'chat_room_page.dart';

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
  final Future<void> Function(String eventId) onDeleteMessage;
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
    required this.onDeleteMessage,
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
      case MessageMenuAction.copyLink:
        await _copyMessageLink(context);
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
          await onDeleteMessage(eventId);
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

  Future<void> _copyMessageLink(BuildContext context) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    try {
      final target = await Hub.roomPermalink(roomId);
      final link = MatrixRoomLink.toEvent(target, eventId).toMatrixToUrl();
      await Clipboard.setData(ClipboardData(text: link));
      messenger.showSnackBar(SnackBar(content: Text(l10n.permalinkCopied)));
    } on HubException catch (error) {
      showHubErrorSnackBarOn(
        messenger,
        l10n.permalinkCopyFailed,
        error,
        kind: ErrorVisibility.essential,
      );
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
        MessageMenuAction.copyLink => (
          Icons.link_rounded,
          l10n.messageActionCopyLink,
        ),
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
