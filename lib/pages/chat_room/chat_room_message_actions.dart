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
  void _returnToLive();
  void _handleTwoPaneTransition();

  /// Runs a fire-and-forget hub command. Its failure is only reported when
  /// the user asked for more error messages: sends show a failed local echo,
  /// and votes, edits, or ended polls visibly stay as they were.
  Future<void> _runRoomCommand(
    Future<void> Function() command,
    String failureMessage,
  ) async {
    try {
      await command();
    } on HubException catch (error) {
      if (!mounted) return;
      showHubErrorSnackBar(context, failureMessage, error);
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
    unawaited(_toggleReactionOnHub(eventId, reactionKey, shortcode));
  }

  Future<void> _toggleReactionOnHub(
    String eventId,
    String reactionKey,
    String? shortcode,
  ) async {
    HubException? error;
    try {
      await Hub.toggleReaction(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        focusedEventId: _focusedTimeline?.focusedEventId,
        eventId: eventId,
        key: reactionKey,
        shortcode: shortcode,
      );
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

  void _votePoll(String pollEventId, String answerId) {
    unawaited(
      _runRoomCommand(
        () => Hub.sendPollVote(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          focusedEventId: _focusedTimeline?.focusedEventId,
          pollEventId: pollEventId,
          answerId: answerId,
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
          TextButton(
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

  Future<void> _showCreatePollDialog() async {
    final questionController = TextEditingController();
    final answerControllers = [
      TextEditingController(),
      TextEditingController(),
    ];

    var hideResultsUntilClosed = false;
    final poll =
        await showDialog<
          ({String question, List<String> answers, bool hideResultsUntilClosed})
        >(
          context: context,
          builder: (context) => StatefulBuilder(
            builder: (context, setDialogState) {
              final colorScheme = Theme.of(context).colorScheme;
              final l10n = context.l10n;
              return AlertDialog(
                title: Text(l10n.chatRoomCreatePollTitle),
                content: SizedBox(
                  width: 420,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextField(
                          controller: questionController,
                          autofocus: true,
                          decoration: InputDecoration(
                            labelText: l10n.chatRoomPollQuestion,
                          ),
                        ),
                        const SizedBox(height: 16),
                        for (
                          var index = 0;
                          index < answerControllers.length;
                          index++
                        )
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: answerControllers[index],
                                    decoration: InputDecoration(
                                      labelText: l10n.chatRoomPollOption(
                                        index + 1,
                                      ),
                                    ),
                                  ),
                                ),
                                if (answerControllers.length > 2)
                                  IconButton(
                                    tooltip: l10n.chatRoomPollRemoveOption,
                                    color: colorScheme.error,
                                    icon: const Icon(
                                      Icons.remove_circle_outline,
                                    ),
                                    onPressed: () {
                                      final controller = answerControllers
                                          .removeAt(index);
                                      controller.dispose();
                                      setDialogState(() {});
                                    },
                                  ),
                              ],
                            ),
                          ),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: answerControllers.length >= 20
                                ? null
                                : () {
                                    answerControllers.add(
                                      TextEditingController(),
                                    );
                                    setDialogState(() {});
                                  },
                            icon: const Icon(Icons.add),
                            label: Text(l10n.chatRoomPollAddOption),
                          ),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(l10n.chatRoomPollHideResults),
                          subtitle: Text(
                            l10n.chatRoomPollHideResultsDescription,
                          ),
                          value: hideResultsUntilClosed,
                          onChanged: (value) {
                            setDialogState(() {
                              hideResultsUntilClosed = value;
                            });
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(l10n.cancel),
                  ),
                  FilledButton(
                    onPressed: () {
                      final question = questionController.text.trim();
                      final answers = answerControllers
                          .map((controller) => controller.text.trim())
                          .where((answer) => answer.isNotEmpty)
                          .toList();
                      if (question.isEmpty || answers.length < 2) {
                        return;
                      }
                      Navigator.of(context).pop((
                        question: question,
                        answers: answers,
                        hideResultsUntilClosed: hideResultsUntilClosed,
                      ));
                    },
                    child: Text(l10n.chatRoomPollCreate),
                  ),
                ],
              );
            },
          ),
        );

    questionController.dispose();
    for (final controller in answerControllers) {
      controller.dispose();
    }

    if (!mounted || poll == null) {
      return;
    }
    _returnToLive();
    unawaited(
      _runRoomCommand(
        () => Hub.sendPoll(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          question: poll.question,
          answers: poll.answers,
          hideResultsUntilClosed: poll.hideResultsUntilClosed,
        ),
        context.l10n.chatRoomCreatePollFailed,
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
        ModalRoute.of(context)?.isCurrent == false) {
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
    final images = _messages
        .where(
          (message) =>
              message.hasImage &&
              !message.isSticker &&
              !_isMediaSpoilerHidden(
                messageId: message.id,
                isSpoiler: message.isSpoiler,
              ),
        )
        .map(_GalleryImageItem.fromMessage)
        .toList(growable: false);
    if (images.isEmpty) {
      return;
    }

    final initialIndex = images.indexWhere(
      (image) => image.messageId == message.id,
    );
    unawaited(
      Navigator.of(context)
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
