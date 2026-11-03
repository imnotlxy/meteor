part of 'chat_room_page.dart';

/// What the user can pick in a message's context menu or in the actions of
/// an unsent message. The page runs them rather than the message row, which
/// can be recycled while a dialog is open or a request is underway, so that
/// the outcome is still reported.
mixin _ChatRoomMessageMenu on State<ChatRoomPage> {
  ChatTimelineSource? get _focusedTimeline;
  void _openUserProfileByUserId(String userId);

  Future<void> _resolveUnsentMessage(
    ChatMessage message,
    _UnsentMessageAction action,
  ) async {
    final transactionId = message.transactionId;
    if (transactionId == null) {
      return;
    }
    try {
      switch (action) {
        case _UnsentMessageAction.retry:
          await Hub.retryMessage(
            widget.roomId,
            transactionId,
            threadRootEventId: widget.threadRootEventId,
          );
        case _UnsentMessageAction.discard:
          await Hub.discardUnsentMessage(
            widget.roomId,
            transactionId,
            threadRootEventId: widget.threadRootEventId,
          );
      }
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(context, switch (action) {
          _UnsentMessageAction.retry => context.l10n.messageResendFailed,
          _UnsentMessageAction.discard => context.l10n.messageDiscardFailed,
        }, error);
      }
    }
  }

  Future<void> _forwardMessage(ChatMessage message) async {
    final summary = await showForwardMessagePage(
      context,
      sourceRoomId: widget.roomId,
      sourceThreadRootEventId: widget.threadRootEventId,
      sourceFocusedEventId: _focusedTimeline?.focusedEventId,
      messages: [message],
    );
    if (mounted && summary != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(summary)));
    }
  }

  Future<void> _addStickerToUserPack(ChatMessage message) async {
    final url = message.plainImageUrl;
    if (url == null) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    final session = AccountSession.current;
    final roomId = widget.roomId;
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

  Future<void> _setPinned(ChatMessage message, {required bool isPinned}) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    try {
      if (isPinned) {
        await Hub.pinMessage(widget.roomId, eventId);
      } else {
        await Hub.unpinMessage(widget.roomId, eventId);
      }
    } on HubException catch (error) {
      if (mounted) {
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

  Future<void> _copyMessageBody(ChatMessage message) async {
    await Clipboard.setData(ClipboardData(text: message.body));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(context.l10n.messageCopied)));
    }
  }

  Future<void> _copyMessageLink(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    try {
      final target = await Hub.roomPermalink(widget.roomId);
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

  Future<void> _confirmAndReportMessage(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }

    final reason = await showReportMessageDialog(context);
    if (reason == null || !mounted) {
      return;
    }

    HubException? error;
    try {
      await Hub.reportMessage(
        roomId: widget.roomId,
        eventId: eventId,
        reason: reason.isEmpty ? null : reason,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) {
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

  Future<void> _showEditHistory(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    await _showMessageEditHistory(
      context,
      pendingEdit: message.hasPendingEdit ? message : null,
      load: () => Hub.messageEditHistory(
        widget.roomId,
        eventId,
        shownEditEventId: message.latestEditEventId,
      ),
      onMentionTap: (userId) {
        Navigator.of(context).pop();
        _openUserProfileByUserId(userId);
      },
    );
  }

  Future<void> _showTextSelectionSheet(ChatMessage message) {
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
                        sheetContext.l10n.messageActionSelectText,
                        style: Theme.of(sheetContext).textTheme.titleMedium,
                      ),
                    ),
                    IconButton(
                      tooltip: sheetContext.l10n.messageCopyEntire,
                      onPressed: () async {
                        Navigator.pop(sheetContext);
                        await _copyMessageBody(message);
                      },
                      icon: const Icon(Icons.copy_all_outlined),
                    ),
                  ],
                ),
                Text(
                  sheetContext.l10n.messageSelectTextHint,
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
}

/// The [_MessageRowActions] of a chat room page, which forward to the page.
///
/// Rows hand actions over after a menu, dialog or request returns, when the
/// row may be recycled; that is fine while the page lives, but once the page
/// is disposed (e.g. the room was left elsewhere) every action is dropped.
class _PageMessageRowActions implements _MessageRowActions {
  final _ChatRoomPageState _page;

  _PageMessageRowActions(this._page);

  bool get _live => _page.mounted;

  @override
  bool get canOpenThreads => !_page._isThread;

  @override
  void openThread(String rootEventId) {
    if (_live) _page._openThread(rootEventId);
  }

  @override
  void openUserProfile(ChatMessage message) {
    if (_live) _page._openUserProfile(message);
  }

  @override
  void openUserProfileByUserId(String userId) {
    if (_live) _page._openUserProfileByUserId(userId);
  }

  @override
  void mention(ChatMessage message) {
    if (_live) _page._onMentionMessage(message);
  }

  @override
  void openImage(ChatMessage message) {
    if (_live) _page._openImageGallery(message);
  }

  @override
  void reply(ChatMessage message) {
    if (_live) _page._replyToMessage(message);
  }

  @override
  void jumpToEvent(String eventId) {
    if (_live) _page._jumpToEvent(eventId);
  }

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async =>
      _live && await _page._fetchReplyDetails(replyEventId);

  @override
  bool isReactionTogglePending(String eventId, String key) =>
      _live && _page._isReactionTogglePending(eventId, key);

  @override
  void toggleReaction(String eventId, String key, {String? shortcode}) {
    if (_live) _page._toggleMessageReaction(eventId, key, shortcode: shortcode);
  }

  @override
  ValueListenable<List<ChatMessageReaction>?> watchReactions(
    ChatMessage message,
  ) => _LiveMessageReactions(
    _page._timelineChanges,
    () => _page._messages,
    message,
  );

  @override
  void votePoll(String pollEventId, String answerId) {
    if (_live) _page._votePoll(pollEventId, answerId);
  }

  @override
  void endPoll(String pollEventId) {
    if (_live) unawaited(_page._confirmEndPoll(pollEventId));
  }

  @override
  Future<void> runMenuAction(
    ChatMessage message,
    MessageMenuAction action,
  ) async {
    if (!_live) {
      return;
    }
    switch (action) {
      case MessageMenuAction.reply:
        _page._replyToMessage(message);
      case MessageMenuAction.replyInThread:
        final eventId = message.eventId;
        if (eventId != null && canOpenThreads) {
          _page._openThread(eventId, focusComposer: true);
        }
      case MessageMenuAction.edit:
        _page._editMessage(message);
      case MessageMenuAction.selectText:
        await _page._showTextSelectionSheet(message);
      case MessageMenuAction.copy:
        await _page._copyMessageBody(message);
      case MessageMenuAction.copyLink:
        await _page._copyMessageLink(message);
      case MessageMenuAction.viewEditHistory:
        await _page._showEditHistory(message);
      case MessageMenuAction.forward:
        await _page._forwardMessage(message);
      case MessageMenuAction.select:
        _page._startSelection(message);
      case MessageMenuAction.pin:
        await _page._setPinned(message, isPinned: true);
      case MessageMenuAction.unpin:
        await _page._setPinned(message, isPinned: false);
      case MessageMenuAction.report:
        await _page._confirmAndReportMessage(message);
      case MessageMenuAction.delete:
        await _page._confirmAndDeleteMessage(message);
      case MessageMenuAction.transcribeAudio:
        await _MessageAudioTranscriptionRepository.instance.transcribe(
          roomId: _page.widget.roomId,
          message: message,
        );
      case MessageMenuAction.addToMyStickers:
        await _page._addStickerToUserPack(message);
    }
  }

  @override
  Future<void> resolveUnsentMessage(
    ChatMessage message,
    _UnsentMessageAction action,
  ) async {
    if (_live) await _page._resolveUnsentMessage(message, action);
  }

  @override
  void finishDissolving(String messageId) {
    if (_live) _page._finishDissolving(messageId);
  }
}
