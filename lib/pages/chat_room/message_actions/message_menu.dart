part of 'chat_message_actions.dart';

/// What the user can pick in a message's context menu or in the actions of
/// an unsent message. The page runs them rather than the message row, which
/// can be recycled while a dialog is open or a request is underway, so that
/// the outcome is still reported.
extension _MessageMenu on ChatMessageActions {
  Future<void> _resolveUnsentMessage(
    ChatMessage message,
    UnsentMessageAction action,
  ) async {
    final transactionId = message.unsentTransactionId;
    if (transactionId == null) {
      return;
    }
    try {
      switch (action) {
        case UnsentMessageAction.retry:
          await _parts.hub.retryMessage(transactionId);
        case UnsentMessageAction.discard:
          await _parts.hub.discardUnsentMessage(transactionId);
      }
    } on HubException catch (error) {
      if (!_isDisposed) {
        _effects.reportFailure(switch (action) {
          UnsentMessageAction.retry => RoomFailure.resendMessage,
          UnsentMessageAction.discard => RoomFailure.discardMessage,
        }, error: error);
      }
    }
  }

  Future<void> _forwardMessage(ChatMessage message) async {
    final summary = await _effects.forwardMessages([message]);
    if (!_isDisposed && summary != null) {
      _effects.showForwardSummary(summary);
    }
  }

  /// Adds the sticker or picture of [message] to the user's own pack, from
  /// where it can be sent as a sticker.
  Future<void> _addImageToUserPack(ChatMessage message) async {
    final image = message.image;
    if (image == null) {
      return;
    }
    final reports = _effects.lastingReports;
    final roomId = this.roomId;
    final description = packDescriptionOf(message, image);
    try {
      final packs = await _parts.hub.addMessageImageToUserPack(
        source: image.source,
        image: ImagePackImage(
          shortcode: shortcodeSuggestion(description),
          url: image.plainUrl ?? '',
          body: description.trimmedOrNull,
          width: image.width,
          height: image.height,
          mimeType: image.mimeType,
          size: image.size,
          isEmoticon: false,
        ),
        roomId: roomId,
      );
      _parts.account.part(ImagePackStore.of).store(roomId, packs);
      reports.showNotice(RoomNotice.addedToStickers);
    } on HubException catch (error) {
      reports.reportFailure(RoomFailure.addToStickers, error: error);
    }
  }

  Future<void> _setPinned(ChatMessage message, {required bool isPinned}) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    try {
      if (isPinned) {
        await _parts.hub.pinMessage(roomId, eventId);
      } else {
        await _parts.hub.unpinMessage(roomId, eventId);
      }
    } on HubException catch (error) {
      if (!_isDisposed) {
        _effects.reportFailure(
          isPinned ? RoomFailure.pinMessage : RoomFailure.unpinMessage,
          error: error,
        );
      }
    }
  }

  Future<void> _copyMessageBody(ChatMessage message) async {
    await Clipboard.setData(ClipboardData(text: message.body));
    if (!_isDisposed) {
      _effects.showNotice(RoomNotice.messageCopied);
    }
  }

  /// Saves the picture the way file messages are saved: where the user picks
  /// on desktop, through the system's save sheet on mobile. The transfers
  /// button follows the download from there.
  Future<void> _saveMessageImage(ChatMessage message) async {
    final image = message.image;
    if (image == null) {
      return;
    }
    final reports = _effects.lastingReports;
    final saveLabel = _effects.saveLabel;
    final download = _parts.account.downloads.of(
      roomId: roomId,
      source: image.source,
      fileName: imageSaveFileName(
        fileName: message.isSticker ? null : image.fileName,
        mimeType: image.mimeType,
        isSticker: message.isSticker,
      ),
      mimeType: image.mimeType,
      declaredSize: image.size,
    );
    await download.start(confirmButtonText: saveLabel);
    if (download.stage
        case FileDownloadStage.locationFailed ||
            FileDownloadStage.startFailed) {
      reports.reportFailure(RoomFailure.saveImage);
    }
  }

  /// Copies the original picture, which the bubble may already have loaded
  /// for showing it full size.
  Future<void> _copyMessageImage(ChatMessage message) async {
    final image = message.image;
    if (image == null) {
      return;
    }
    final source = image.source;
    final reports = _effects.lastingReports;
    final images = MessageImageRepository.instance;
    final key = images.buildKey(roomId, source);
    await images.request(
      roomId: roomId,
      imageSource: source,
      imageThumbnailSource: null,
      width: image.width ?? 0,
      height: image.height ?? 0,
      original: true,
      retryIfFailed: true,
    );
    final bytes = images.cachedBytesFor(key, original: true);
    var copied = false;
    if (bytes != null) {
      try {
        await ImageClipboard.instance.write(bytes, mimeType: image.mimeType);
        copied = true;
      } on ImageClipboardException catch (e) {
        if (e.error == ImageClipboardError.busy) {
          return;
        }
      }
    }
    if (!copied) {
      reports.reportFailure(RoomFailure.copyImage);
    }
  }

  /// Answers [message] in the direct chat with its sender, opened or created
  /// like from their profile. A reply relation cannot point into another
  /// room, so the composer there starts with a quote linking back to it.
  Future<void> _replyPrivately(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    final reports = _effects.lastingReports;
    final header = _effects.privateReplyQuoteHeader(
      message.senderName,
      _roomName,
    );
    final content = _quotableContentOf(message);
    final String directRoomId;
    final MatrixRoomLink quotedEvent;
    try {
      final target = await _parts.hub.roomPermalink(roomId);
      quotedEvent = MatrixRoomLink.toEvent(target, eventId);
      directRoomId = await _parts.hub.createDirectChat(message.senderId);
    } on HubException catch (error) {
      reports.reportFailure(RoomFailure.createDirectChat, error: error);
      return;
    }
    final quote = privateReplyQuote(
      header: header,
      permalink: quotedEvent.toMatrixToUrl(),
      content: content,
    );
    await _parts.account.drafts.appendToMessage(
      directRoomId,
      null,
      composerDraftOf(quote),
      quotedEvent: quotedEvent,
    );
    MatrixLinkRouter.instance.open(MatrixRoomLink(directRoomId));
  }

  Future<void> _copyMessageLink(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    final reports = _effects.lastingReports;
    try {
      final target = await _parts.hub.roomPermalink(roomId);
      final link = MatrixRoomLink.toEvent(target, eventId).toMatrixToUrl();
      await Clipboard.setData(ClipboardData(text: link));
      reports.showNotice(RoomNotice.permalinkCopied);
    } on HubException catch (error) {
      reports.reportFailure(RoomFailure.copyPermalink, error: error);
    }
  }

  Future<void> _confirmAndReportMessage(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }

    final reason = await _effects.askReportReason();
    if (reason == null || _isDisposed) {
      return;
    }

    HubException? error;
    try {
      await _parts.hub.reportMessage(
        roomId: roomId,
        eventId: eventId,
        reason: reason.isEmpty ? null : reason,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (_isDisposed) {
      return;
    }
    if (error != null) {
      _effects.reportFailure(RoomFailure.reportMessage, error: error);
      return;
    }
    _effects.showNotice(RoomNotice.messageReported);
  }

  Future<void> _showEditHistory(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    await _effects.showEditHistory(
      pendingEdit: message.hasPendingEdit ? message : null,
      load: () => _parts.hub.messageEditHistory(
        roomId,
        eventId,
        shownEditEventId: message.latestEditEventId,
      ),
      onOpenProfile: _openUserProfileByUserId,
    );
  }

  Future<void> _showEventSource(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    await _effects.showEventSource(eventId);
  }

  Future<void> _showTextSelectionSheet(ChatMessage message) =>
      _effects.showTextSelection(
        message,
        onCopyAll: () => unawaited(_copyMessageBody(message)),
        onReply: message.eventId == null
            ? null
            : (selectedText) =>
                  _composer.replyTo(message, quotedText: selectedText),
      );

  /// What a quote of [message] shows: its text with the formatting the
  /// composer keeps, but without mention pills, which would notify everyone
  /// mentioned again; media without a caption is named by its kind.
  FormattedText _quotableContentOf(ChatMessage message) {
    if (message.body.trim().isEmpty) {
      return FormattedText(_effects.previewTextOf(message));
    }
    return importFormattedBody(message.formattedBody)?.text ??
        FormattedText(message.body);
  }
}

/// What a pack says its copy of the picture of [message] shows, which the
/// shortcode is made of too: the alt text of a sticker or the caption of a
/// picture, or else the name of the file without its extension.
@visibleForTesting
String packDescriptionOf(ChatMessage message, ChatImage image) {
  final fileName = image.fileName?.trim() ?? '';
  final body = message.body.trim();
  if (body.isNotEmpty && body != fileName) {
    return body;
  }
  final extension = fileExtension(fileName);
  return extension.isEmpty
      ? fileName
      : fileName.substring(0, fileName.length - extension.length - 1);
}

/// The [MessageRowActions] of a chat room page, which forward to its
/// [ChatMessageActions].
///
/// Rows hand actions over after a menu, dialog or request returns, when the
/// row may be recycled; that is fine while the page lives, but once the page
/// is disposed (e.g. the room was left elsewhere) every action is dropped.
class _ChatMessageRowActions implements MessageRowActions {
  final ChatMessageActions _actions;

  _ChatMessageRowActions(this._actions);

  bool get _live => !_actions._isDisposed;

  @override
  bool get canOpenThreads => !_actions._isThread;

  @override
  bool get canReplyPrivately => _actions._parts.directUserId == null;

  @override
  void openThread(String rootEventId) {
    if (_live) _actions._effects.openThread(rootEventId);
  }

  @override
  void openUserProfile(ChatMessage message) {
    if (_live) _actions._openUserProfile(message);
  }

  @override
  void openUserProfileByUserId(String userId) {
    if (_live) _actions._openUserProfileByUserId(userId);
  }

  @override
  void mention(ChatMessage message) {
    if (_live) _actions._composer.mentionSender(message);
  }

  @override
  void openImage(ChatMessage message) {
    if (_live) _actions._openImageGallery(message);
  }

  @override
  void reply(ChatMessage message, {String? quotedText}) {
    if (_live) _actions._composer.replyTo(message, quotedText: quotedText);
  }

  @override
  void jumpToEvent(String eventId) {
    if (_live) _actions._timeline.jumpToEvent(eventId);
  }

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async =>
      _live && await _actions._timeline.fetchReplyDetails(replyEventId);

  @override
  bool isReactionTogglePending(String eventId, String key) =>
      _live && _actions._isReactionTogglePending(eventId, key);

  @override
  void toggleReaction(String eventId, String key, {String? shortcode}) {
    if (_live) {
      _actions._toggleMessageReaction(eventId, key, shortcode: shortcode);
    }
  }

  @override
  ValueListenable<List<ChatMessageReaction>?> watchReactions(
    ChatMessage message,
  ) => LiveMessagePart(
    _actions._timelineChanges,
    () => _actions._messages,
    message,
    (message) => message.reactions,
  );

  @override
  ValueListenable<ChatPoll?> watchPoll(ChatMessage message) => LiveMessagePart(
    _actions._timelineChanges,
    () => _actions._messages,
    message,
    (message) => message.poll,
  );

  @override
  void votePoll(String pollEventId, String answerId) {
    if (_live) _actions._votePoll(pollEventId, answerId);
  }

  @override
  void endPoll(String pollEventId) {
    if (_live) unawaited(_actions._confirmEndPoll(pollEventId));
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
        _actions._composer.replyTo(message);
      case MessageMenuAction.replyPrivately:
        await _actions._replyPrivately(message);
      case MessageMenuAction.saveImage:
        await _actions._saveMessageImage(message);
      case MessageMenuAction.copyImage:
        await _actions._copyMessageImage(message);
      case MessageMenuAction.replyInThread:
        final eventId = message.eventId;
        if (eventId != null && canOpenThreads) {
          _actions._effects.openThread(eventId, focusComposer: true);
        }
      case MessageMenuAction.edit:
        if (message.content is PollContent) {
          await _actions._editPoll(message);
        } else {
          _actions._composer.edit(message);
        }
      case MessageMenuAction.selectText:
        await _actions._showTextSelectionSheet(message);
      case MessageMenuAction.copy:
        await _actions._copyMessageBody(message);
      case MessageMenuAction.copyLink:
        await _actions._copyMessageLink(message);
      case MessageMenuAction.viewEditHistory:
        await _actions._showEditHistory(message);
      case MessageMenuAction.forward:
        await _actions._forwardMessage(message);
      case MessageMenuAction.select:
        _actions._startSelection(message);
      case MessageMenuAction.pin:
        await _actions._setPinned(message, isPinned: true);
      case MessageMenuAction.unpin:
        await _actions._setPinned(message, isPinned: false);
      case MessageMenuAction.report:
        await _actions._confirmAndReportMessage(message);
      case MessageMenuAction.delete:
        await _actions._confirmAndDeleteMessage(message);
      case MessageMenuAction.transcribeAudio:
        await _actions._effects.transcribeAudio(message);
      case MessageMenuAction.addToMyStickers:
        await _actions._addImageToUserPack(message);
      case MessageMenuAction.viewSource:
        await _actions._showEventSource(message);
    }
  }

  @override
  Future<void> resolveUnsentMessage(
    ChatMessage message,
    UnsentMessageAction action,
  ) async {
    if (_live) await _actions._resolveUnsentMessage(message, action);
  }

  @override
  void finishDissolving(String messageId) {
    if (_live) _actions._timeline.finishDissolving(messageId);
  }
}
