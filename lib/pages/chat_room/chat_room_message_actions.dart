part of 'chat_room_page.dart';

/// What the user can do with the messages a chat room shows: react, vote in
/// and end polls, act on a selection of messages, and open a sender's
/// profile or the images.
mixin _ChatRoomMessageActions on State<ChatRoomPage> {
  final MessageSelectionController _selection = MessageSelectionController();

  // Bumped when bubble-visible state that is only reachable through
  // callbacks (e.g. pending reaction toggles) changes.
  int _messageInteractionRevision = 0;

  final Map<String, Set<String>> _pendingReactionToggles = {};

  final _OwnDeletions _ownDeletions = _OwnDeletions();

  FocusNode get _inputFocusNode;
  List<ChatMessage> get _messages;
  ChatTimelineSource? get _focusedTimeline;
  List<RoomMember> get _roomMembers;
  ValueNotifier<int> get _timelineChanges;
  void _returnToLive();
  void _handleTwoPaneTransition();

  /// Runs a fire-and-forget hub command. By default its failure is only
  /// reported when the user asked for more error messages, as votes and ended
  /// polls visibly stay as they were. What fails to be queued leaves no local
  /// echo though, so such a command passes [ErrorVisibility.essential].
  Future<void> _runRoomCommand(
    Future<void> Function() command,
    String failureMessage, {
    ErrorVisibility kind = ErrorVisibility.visible,
  }) async {
    try {
      await command();
    } on HubException catch (error) {
      if (!mounted) return;
      showHubErrorSnackBar(context, failureMessage, error, kind: kind);
    }
  }

  bool _isReactionTogglePending(String eventId, String key) {
    return _pendingReactionToggles[eventId]?.contains(key.trim()) ?? false;
  }

  void _toggleMessageReaction(String eventId, String key, {String? shortcode}) {
    final reactionKey = key.trim();
    if (reactionKey.isEmpty || _isReactionTogglePending(eventId, reactionKey)) {
      return;
    }

    setState(() {
      _pendingReactionToggles
          .putIfAbsent(eventId, () => <String>{})
          .add(reactionKey);
      _messageInteractionRevision++;
    });
    // Taking a reaction back is the lesser gesture, so it gets the softer
    // tick; adding one gets the light tap the voice message send uses too.
    unawaited(
      _hasOwnReaction(eventId, reactionKey)
          ? HapticFeedback.selectionClick()
          : HapticFeedback.lightImpact(),
    );
    unawaited(_toggleReactionOnHub(eventId, reactionKey, shortcode));
  }

  bool _hasOwnReaction(String eventId, String key) {
    for (final message in _messages) {
      if (message.eventId == eventId) {
        return message.reactions.any(
          (reaction) => reaction.isMe && reaction.key == key,
        );
      }
    }
    return false;
  }

  Future<void> _toggleReactionOnHub(
    String eventId,
    String reactionKey,
    String? shortcode,
  ) async {
    HubException? error;
    try {
      final added = await Hub.toggleReaction(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        focusedEventId: _focusedTimeline?.focusedEventId,
        eventId: eventId,
        key: reactionKey,
        shortcode: shortcode,
      );
      if (added) {
        EmojiPreferences.instance.recordReaction(reactionKey);
      }
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    if (_removePendingReactionToggle(eventId, reactionKey)) {
      setState(() {
        _messageInteractionRevision++;
      });
    }
    if (error != null) {
      showHubErrorSnackBar(context, context.l10n.chatRoomReactionFailed, error);
    }
  }

  bool _removePendingReactionToggle(String eventId, String key) {
    final pendingKeys = _pendingReactionToggles[eventId];
    if (pendingKeys == null) {
      return false;
    }

    final removed = pendingKeys.remove(key.trim());
    if (pendingKeys.isEmpty) {
      _pendingReactionToggles.remove(eventId);
    }
    return removed;
  }

  void _votePoll(String pollEventId, List<String> answerIds) {
    unawaited(
      _runRoomCommand(
        () => Hub.sendPollVote(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          focusedEventId: _focusedTimeline?.focusedEventId,
          pollEventId: pollEventId,
          answerIds: answerIds,
        ),
        context.l10n.chatRoomVoteFailed,
      ),
    );
  }

  Future<void> _confirmEndPoll(String pollEventId) async {
    final shouldEnd = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.chatRoomEndPollTitle),
        content: Text(context.l10n.chatRoomEndPollMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.chatRoomEndPoll),
          ),
        ],
      ),
    );
    if (!mounted || shouldEnd != true) {
      return;
    }

    unawaited(
      _runRoomCommand(
        () => Hub.endPoll(
          widget.roomId,
          pollEventId,
          threadRootEventId: widget.threadRootEventId,
          focusedEventId: _focusedTimeline?.focusedEventId,
        ),
        context.l10n.chatRoomEndPollFailed,
      ),
    );
  }

  /// The dialog itself sends the poll, so what was filled in survives a
  /// failure.
  Future<void> _showCreatePollDialog() async {
    final poll = await showCreatePollDialog(
      context,
      onSend: (poll) => Hub.sendPoll(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        question: poll.question,
        answers: poll.answers,
        hideResultsUntilClosed: poll.hideResultsUntilClosed,
        maxSelections: poll.maxSelections,
      ),
    );
    if (mounted && poll != null) {
      _returnToLive();
    }
  }

  /// The dialog itself sends the edit, so it can stay open and say so when
  /// someone voted in the meantime.
  Future<void> _editPoll(ChatMessage message) async {
    final pollEventId = message.eventId;
    if (pollEventId == null) {
      return;
    }
    await showEditPollDialog(
      context,
      poll: _LiveMessagePart(
        _timelineChanges,
        () => _messages,
        message,
        (message) => message.poll,
      ),
      onSave: (draft) => Hub.editPoll(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        focusedEventId: _focusedTimeline?.focusedEventId,
        pollEventId: pollEventId,
        question: draft.question,
        answers: draft.answers,
        hideResultsUntilClosed: draft.hideResultsUntilClosed,
        maxSelections: draft.maxSelections,
      ),
    );
  }

  void _handleSelectionChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _startSelection(ChatMessage message) {
    _inputFocusNode.unfocus();
    _selection.start(message);
  }

  /// A global handler rather than a shortcut on a focus node: closing the
  /// context menu that started selection mode restores focus elsewhere, and
  /// Escape must work no matter what is focused.
  bool _handleSelectionEscape(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape ||
        !_selection.isActive ||
        !mounted ||
        !isRouteOnTop(context)) {
      return false;
    }
    _selection.clear();
    return true;
  }

  Future<void> _copySelectedMessages() async {
    final messages = _selection.selectedIn(_messages);
    await Clipboard.setData(
      ClipboardData(text: selectionClipboardText(messages)),
    );
    _selection.clear();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.l10n.chatRoomMessagesCopied(messages.length)),
        ),
      );
    }
  }

  Future<void> _forwardSelectedMessages() async {
    final messages = _selection.selectedIn(_messages);
    if (messages.isEmpty || !_selection.canForwardAll) {
      return;
    }
    final summary = await showForwardMessagePage(
      context,
      sourceRoomId: widget.roomId,
      sourceThreadRootEventId: widget.threadRootEventId,
      sourceFocusedEventId: _focusedTimeline?.focusedEventId,
      messages: messages,
    );
    if (!mounted || summary == null) {
      return;
    }
    _selection.clear();
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(summary)));
  }

  Future<void> _deleteMessage(String eventId) {
    _ownDeletions.begin([eventId]);
    return _requestDeletion(
      eventId,
      focusedEventId: _focusedTimeline?.focusedEventId,
    );
  }

  Future<void> _confirmAndDeleteMessage(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    final shouldDelete = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => const _DeleteMessageDialog(),
    );
    if (shouldDelete != true || !mounted) {
      return;
    }
    try {
      await _deleteMessage(eventId);
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(context, context.l10n.messageDeleteFailed, error);
      }
    }
  }

  Future<void> _requestDeletion(
    String eventId, {
    required String? focusedEventId,
  }) async {
    try {
      await Hub.deleteMessage(
        widget.roomId,
        eventId,
        threadRootEventId: widget.threadRootEventId,
        focusedEventId: focusedEventId,
      );
    } on HubException {
      _ownDeletions.cancel(eventId);
      rethrow;
    }
  }

  Future<void> _deleteSelectedMessages() async {
    final messages = _selection.selectedIn(_messages);
    if (messages.isEmpty || !_selection.canDeleteAll) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _DeleteMessageDialog(count: messages.length),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    _selection.clear();
    final eventIds = [for (final message in messages) message.eventId!];
    _ownDeletions.begin(eventIds);
    final focusedEventId = _focusedTimeline?.focusedEventId;
    final failures = await countFailures(
      eventIds,
      (eventId) => _requestDeletion(eventId, focusedEventId: focusedEventId),
    );
    if (!mounted) {
      return;
    }
    final total = messages.length;
    if (failures > 0) {
      showErrorSnackBar(
        context,
        context.l10n.chatRoomMessagesDeleteFailed(total, failures),
        kind: ErrorVisibility.essential,
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.chatRoomMessagesDeleted(total))),
    );
  }

  void _openUserProfile(ChatMessage message) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: message.senderId,
          displayName: message.senderName,
          avatarUrl: message.senderAvatarUrl,
          sourceRoomId: widget.roomId,
        ),
      ),
    );
  }

  void _openUserProfileByUserId(String userId) {
    final member = _roomMembers.where((m) => m.userId == userId).firstOrNull;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: userId,
          displayName: member?.displayName ?? userId,
          avatarUrl: member?.avatarUrl,
          sourceRoomId: widget.roomId,
        ),
      ),
    );
  }

  void _openImageGallery(ChatMessage message) {
    // Opening it is asking for it, so settings that tighten later leave it.
    MediaPreviewPolicy.instance.reveal(message.id);
    final images = [
      for (final message in _messages)
        if (message.content case ImageContent(:final image, :final spoiler)
            when !_isMediaSpoilerHidden(
                  messageId: message.id,
                  isSpoiler: spoiler != null,
                ) &&
                !_isMediaPreviewHidden(
                  roomId: widget.roomId,
                  messageId: message.id,
                  isOwn: message.isMe,
                ))
          _GalleryImageItem.ofImage(message, image, isSpoiler: spoiler != null),
    ];
    if (images.isEmpty) {
      return;
    }

    final initialIndex = images.indexWhere(
      (image) => image.messageId == message.id,
    );
    unawaited(
      // Media fills the window, not the detail pane the room may be in.
      Navigator.of(context, rootNavigator: true)
          .push(
            MaterialPageRoute(
              builder: (context) => _ImageGalleryPage(
                roomId: widget.roomId,
                images: images,
                initialIndex: initialIndex < 0 ? 0 : initialIndex,
                onSaveEditedImage: (bytes) =>
                    _saveEditedGalleryImage(context, bytes),
              ),
            ),
          )
          .then((_) {
            if (mounted) {
              _handleTwoPaneTransition();
            }
          }),
    );
  }
}
