part of 'chat_room_page.dart';

/// The composer of a chat room: its text and drafts, mentions, emoticons,
/// and the message it replies to or edits, and sending what it holds.
mixin _ChatRoomComposer on State<ChatRoomPage>, _ChatRoomVoiceRecording {
  @override
  final FormattingTextEditingController _textController =
      FormattingTextEditingController();

  @override
  late final FocusNode _inputFocusNode;

  /// The text field's undo history, which [_undoShortcodeConversion] steps
  /// back in.
  final UndoHistoryController _composerUndoController = UndoHistoryController();

  @override
  ChatMessage? _replyingToMessage;
  @override
  ChatMessage? _editingMessage;
  FormattedText? _editingOriginalText;

  /// The reply or edit target of a restored draft while it is shown as a
  /// stand-in, until the timeline loads the real message.
  String? _unresolvedDraftTargetEventId;

  /// The drafts of this room or thread live in their controller; the
  /// composer only shows them.
  late ComposerDraftAttachment _drafts;

  /// The draft the composer shows, as last taken from or given to
  /// [_drafts].
  ComposerDraft _shownDraft = ComposerDraft.empty;
  bool _isShowingDraft = false;
  bool _hasShownInitialDraft = false;
  bool _isShowingPendingEdit = false;

  /// The message just picked for editing, which may not be in [_messages].
  ChatMessage? _editTargetMessage;

  final List<MentionTarget> _mentionEntries = [];
  final Map<String, ImagePackImage> _emoticonsByShortcode = {};

  String? _mentionQuery;

  /// Where the `@` of [_mentionQuery] sits in the text.
  int _mentionStart = -1;
  int _highlightedMentionIndex = 0;

  /// The mention that Esc closed the suggestions for; they stay closed until
  /// the query or its position changes.
  ({int start, String query})? _dismissedMention;

  /// The `:shortcode` being typed and the emoji it suggests, computed as the
  /// text changes rather than while building.
  ShortcodeQuery? _emojiQuery;
  List<EmojiSuggestion> _emojiSuggestions = const [];
  int _highlightedEmojiIndex = 0;

  /// The shortcode that Esc closed the suggestions for.
  ShortcodeQuery? _dismissedEmojiQuery;

  /// The image packs of this room, loaded once the text may hold a
  /// shortcode; sending waits for [_imagePacksLoad] so that no emoticon of
  /// them goes out as plain text.
  List<ImagePack> _imagePacks = const [];
  Future<List<ImagePack>>? _imagePacksLoad;

  /// The text before the latest change, to tell a typed closing colon from
  /// pasted or restored text.
  String _previousComposerText = '';

  /// The latest typed shortcode replaced by its emoji, which an undo right
  /// after it turns back into the shortcode.
  ({TextEditingValue before, String afterText})? _lastShortcodeConversion;

  /// The text whose shortcode an undo turned back, which must not be
  /// replaced again.
  String? _declinedShortcodeText;
  bool _isUndoingShortcodeConversion = false;

  final ImagePicker _imagePicker = ImagePicker();

  TypingNoticeSender get _typingNotices;
  List<ChatMessage> get _timelineMessages;
  ChatTimelineSource? get _focusedTimeline;
  List<RoomMember> get _roomMembers;
  bool get _roomMembersLoaded;
  Future<void> _requestRoomMembers();
  Future<void> _runRoomCommand(
    Future<void> Function() command,
    String failureMessage,
  );

  bool _cancelReplyOrEdit() {
    if (_editingMessage != null) {
      _cancelEdit();
      return true;
    }
    if (_replyingToMessage != null) {
      _cancelReply();
      return true;
    }
    return false;
  }

  void _onTextChanged() {
    final previousText = _previousComposerText;
    final text = _textController.text;
    _previousComposerText = text;
    if (_lastShortcodeConversion?.afterText != text) {
      _lastShortcodeConversion = null;
    }
    _requestImagePacksFor(text);
    if (!_isShowingDraft &&
        !_isUndoingShortcodeConversion &&
        _completeTypedShortcode(previousText)) {
      return;
    }
    _updateMentionQuery();
    _updateEmojiQuery();
    if (_isShowingDraft) {
      _typingNotices.reset(_textController.text);
    } else {
      _typingNotices.composerChanged(_textController.text);
    }
    _reportComposerChange();
  }

  ComposerDraftAttachment _attachDrafts() {
    final attachment = ComposerDraftRegistry.instance.attach(
      widget.roomId,
      widget.threadRootEventId,
      isComposerBusy: () => _pendingVoiceRecording != null || _isRecordingVoice,
    );
    attachment.controller.addListener(_showDrafts);
    return attachment;
  }

  void _detachDrafts() {
    _drafts.controller.removeListener(_showDrafts);
    unawaited(_drafts.detach());
  }

  void _reportComposerChange() {
    if (_isShowingDraft) {
      return;
    }
    final draft = _composerDraft();
    _shownDraft = draft;
    _drafts.controller.updateShown(draft);
  }

  /// Shows what the draft controller holds, unless the composer already does,
  /// so that typing is not interrupted by changes it caused itself.
  void _showDrafts() {
    if (!mounted) {
      return;
    }
    final drafts = _drafts.controller;
    final shown = drafts.shown;
    if (shown != _shownDraft || (_editingMessage != null) != drafts.isEditing) {
      _isShowingDraft = true;
      try {
        _applyDraft(shown, targetMessage: _editTargetMessage);
      } finally {
        _isShowingDraft = false;
      }
      _shownDraft = shown;
    }
    if (drafts.hasPendingEdit != _isShowingPendingEdit) {
      setState(() => _isShowingPendingEdit = drafts.hasPendingEdit);
    }
    _editTargetMessage = null;
  }

  ComposerDraft _composerDraft() {
    final editEventId = _editingMessage?.eventId;
    final replyEventId = _replyingToMessage?.eventId;
    return composerDraftOf(
      _textController.formattedText,
      mentions: _mentionEntries,
      emoticonUrlsByShortcode: _emoticonUrls(
        _imagePacks,
        _emoticonsByShortcode,
      ),
      target: editEventId != null
          ? ComposerDraftTarget.edit(editEventId)
          : replyEventId != null
          ? ComposerDraftTarget.reply(replyEventId)
          : null,
    );
  }

  void _resumePendingEdit() {
    _discardPendingVoiceRecording();
    _drafts.controller.resumeEdit();
    _inputFocusNode.requestFocus();
  }

  void _applyDraft(ComposerDraft draft, {ChatMessage? targetMessage}) {
    _loadComposerContent(composerContentOf(draft), draft.htmlText);
    final target = draft.target;
    _unresolvedDraftTargetEventId = null;
    final resolvedTarget = target == null
        ? null
        : targetMessage?.eventId == target.eventId
        ? targetMessage
        : _draftTargetMessage(target.eventId);
    final isEditing = target?.kind == ComposerDraftTargetKind.edit;
    setState(() {
      _mentionQuery = null;
      _emojiQuery = null;
      _emojiSuggestions = const [];
      _replyingToMessage = isEditing ? null : resolvedTarget;
      _editingMessage = isEditing ? resolvedTarget : null;
      _editingOriginalText = isEditing && _unresolvedDraftTargetEventId == null
          ? _editableTextOf(resolvedTarget!)
          : null;
    });
    if (_unresolvedDraftTargetEventId case final eventId?) {
      unawaited(_fetchDraftTargetPreview(eventId));
    }
  }

  /// Fills the composer the same way for drafts and for message edits.
  void _loadComposerContent(ImportedMessage content, String? formattedBody) {
    _mentionEntries.clear();
    for (final mention in content.mentions) {
      _addMentionEntry(mention.userId, mention.displayName);
    }
    _emoticonsByShortcode.clear();
    _rememberEmoticonsIn(formattedBody);
    _lastShortcodeConversion = null;
    _declinedShortcodeText = null;
    _textController.formattedText = content.text;
  }

  FormattedText _editableTextOf(ChatMessage message) {
    final imported = importFormattedBody(message.formattedBody);
    return (imported?.text ?? FormattedText(message.body)).trimmed();
  }

  /// The loaded message with [eventId], or a stand-in that keeps the reply or
  /// edit relation until the real message is known.
  ChatMessage _draftTargetMessage(String eventId) {
    for (final message in _timelineMessages) {
      if (message.eventId == eventId) {
        _unresolvedDraftTargetEventId = null;
        return message;
      }
    }
    _unresolvedDraftTargetEventId = eventId;
    final l10n = context.l10n;
    return ChatMessage(
      id: eventId,
      eventId: eventId,
      senderId: '',
      senderName: l10n.composeDraftTargetSender,
      body: l10n.messageNotLoaded,
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      isMe: false,
    );
  }

  Future<void> _fetchDraftTargetPreview(String eventId) async {
    ThreadEventPreview? preview;
    try {
      preview = await Hub.roomEventPreview(widget.roomId, eventId);
    } on HubException {
      return;
    }
    if (!mounted ||
        preview == null ||
        _unresolvedDraftTargetEventId != eventId) {
      return;
    }
    final l10n = context.l10n;
    _replaceDraftTarget(
      ChatMessage(
        id: eventId,
        eventId: eventId,
        senderId: preview.senderId,
        senderName: preview.senderName,
        body: preview.preview.describe(l10n),
        textKind: preview.preview.isEmote
            ? ChatTextKind.emote
            : ChatTextKind.text,
        timestamp: preview.timestamp,
        isMe: false,
      ),
      isResolved: false,
    );
  }

  /// Swaps the stand-in of a restored draft's target for the timeline's
  /// message once it has been loaded.
  void _resolveDraftTargetFromTimeline() {
    final eventId = _unresolvedDraftTargetEventId;
    if (eventId == null) {
      return;
    }
    for (final message in _timelineMessages) {
      if (message.eventId == eventId) {
        _replaceDraftTarget(message, isResolved: true);
        return;
      }
    }
  }

  void _replaceDraftTarget(ChatMessage message, {required bool isResolved}) {
    setState(() {
      if (_replyingToMessage?.eventId == message.eventId) {
        _replyingToMessage = message;
      } else if (_editingMessage?.eventId == message.eventId) {
        _editingMessage = message;
        if (isResolved) {
          _editingOriginalText = _editableTextOf(message);
        }
      }
      if (isResolved) {
        _unresolvedDraftTargetEventId = null;
      }
    });
  }

  void _updateMentionQuery() {
    final text = _textController.text;
    final selection = _textController.selection;
    if (!selection.isValid || !selection.isCollapsed) {
      _setMentionQuery(null);
      return;
    }
    final cursor = selection.baseOffset;
    if (cursor < 0 || cursor > text.length) {
      _setMentionQuery(null);
      return;
    }
    final beforeCursor = text.substring(0, cursor);
    final atIndex = beforeCursor.lastIndexOf('@');
    if (atIndex < 0) {
      _setMentionQuery(null);
      return;
    }
    if (atIndex > 0) {
      final prevChar = text[atIndex - 1];
      if (prevChar != ' ' && prevChar != '\n' && prevChar != '\t') {
        _setMentionQuery(null);
        return;
      }
    }
    final query = text.substring(atIndex + 1, cursor);
    if (query.contains(RegExp(r'\s'))) {
      _setMentionQuery(null);
      return;
    }
    if (_dismissedMention == (start: atIndex, query: query)) {
      return;
    }
    _requestRoomMembers();
    _setMentionQuery(query, start: atIndex);
  }

  /// Sends what the composer shows and clears it. The draft controller keeps
  /// the content until the message is queued, and takes it back when that
  /// fails, whether or not this page is still open.
  Future<void> _sendComposerContent(
    Future<void> Function() command,
    String failureMessage,
  ) async {
    _reportComposerChange();
    _typingNotices.stop();
    final send = _drafts.controller.beginSend();
    try {
      await command();
    } on HubException catch (error) {
      send.failed();
      if (!mounted) return;
      showHubErrorSnackBar(context, failureMessage, error);
      return;
    }
    send.succeeded();
  }

  void _setMentionQuery(String? query, {int start = -1}) {
    _dismissedMention = null;
    if (query == _mentionQuery && start == _mentionStart) {
      return;
    }
    setState(() {
      _mentionQuery = query;
      _mentionStart = start;
      _highlightedMentionIndex = 0;
    });
  }

  void _moveMentionHighlight(int delta) {
    final count = _filteredMentionSuggestions.length;
    if (count == 0) {
      return;
    }
    setState(() {
      _highlightedMentionIndex = (_highlightedMentionIndex + delta) % count;
    });
  }

  void _selectHighlightedMention() {
    final suggestions = _filteredMentionSuggestions;
    if (suggestions.isEmpty) {
      return;
    }
    _selectMention(
      suggestions[_highlightedMentionIndex.clamp(0, suggestions.length - 1)],
    );
  }

  void _dismissMentionSuggestions() {
    final query = _mentionQuery;
    if (query == null) {
      return;
    }
    final dismissed = (start: _mentionStart, query: query);
    _setMentionQuery(null);
    _dismissedMention = dismissed;
  }

  List<RoomMember> get _filteredMentionSuggestions {
    final query = _mentionQuery;
    if (query == null || !_roomMembersLoaded) {
      return const [];
    }
    final lowerQuery = query.toLowerCase();
    return _roomMembers
        .where((member) {
          if (member.isCurrentUser) return false;
          return member.displayName.toLowerCase().contains(lowerQuery) ||
              member.userId.toLowerCase().contains(lowerQuery);
        })
        .take(5)
        .toList();
  }

  void _selectMention(RoomMember member) {
    final text = _textController.text;
    final selection = _textController.selection;
    if (!selection.isValid || !selection.isCollapsed) {
      return;
    }
    final cursor = selection.baseOffset;
    final beforeCursor = text.substring(0, cursor);
    final atIndex = beforeCursor.lastIndexOf('@');
    if (atIndex < 0) {
      return;
    }
    final displayName = member.displayName.isNotEmpty
        ? member.displayName
        : member.userId;
    final replacement = '@$displayName ';
    final newText =
        text.substring(0, atIndex) + replacement + text.substring(cursor);
    _textController.text = newText;
    _textController.selection = TextSelection.collapsed(
      offset: atIndex + replacement.length,
    );
    _addMentionEntry(member.userId, displayName);
    _setMentionQuery(null);
    _inputFocusNode.requestFocus();
  }

  void _onMentionMessage(ChatMessage message) {
    final displayName = message.senderName.isNotEmpty
        ? message.senderName
        : message.senderId;
    final text = _textController.text;
    final selection = _textController.selection;
    final cursor = selection.isValid && selection.isCollapsed
        ? selection.baseOffset
        : text.length;
    final prefix =
        (cursor > 0 && text[cursor - 1] != ' ' && text[cursor - 1] != '\n')
        ? ' '
        : '';
    final insertion = '$prefix@$displayName ';
    final newText =
        text.substring(0, cursor) + insertion + text.substring(cursor);
    _textController.text = newText;
    final newCursor = cursor + insertion.length;
    _textController.selection = TextSelection.collapsed(offset: newCursor);
    _addMentionEntry(message.senderId, displayName);
    _setMentionQuery(null);
    _inputFocusNode.requestFocus();
  }

  void _addMentionEntry(String userId, String displayName) {
    for (final entry in _mentionEntries) {
      if (entry.userId == userId) {
        return;
      }
    }
    _mentionEntries.add(
      MentionTarget(userId: userId, displayName: displayName),
    );
    _reportComposerChange();
  }

  bool get _showsComposerSuggestions =>
      _emojiSuggestions.isNotEmpty || _filteredMentionSuggestions.isNotEmpty;

  void _moveSuggestionHighlight(int delta) => _emojiSuggestions.isNotEmpty
      ? _moveEmojiHighlight(delta)
      : _moveMentionHighlight(delta);

  void _pickHighlightedSuggestion() => _emojiSuggestions.isNotEmpty
      ? _selectHighlightedEmoji()
      : _selectHighlightedMention();

  void _dismissComposerSuggestions() => _emojiSuggestions.isNotEmpty
      ? _dismissEmojiSuggestions()
      : _dismissMentionSuggestions();

  void _prepareEmojiCompletion() {
    if (_inputFocusNode.hasFocus) {
      unawaited(EmojiShortcodeIndex.prepare());
    }
  }

  bool get _treatsMessagesAsMarkdown =>
      AppSettingsScope.of(context).treatMessagesAsMarkdown;

  void _updateEmojiQuery() {
    if (_textController.value.isImeComposing) {
      _hideEmojiSuggestionsWhileComposing();
      return;
    }
    final selection = _textController.selection;
    final formatted = _textController.formattedText;
    if (!selection.isValid ||
        !selection.isCollapsed ||
        formatted.text != _textController.text) {
      _setEmojiQuery(null);
      return;
    }
    final query = shortcodeQueryAt(
      formatted,
      selection.baseOffset,
      markdown: _treatsMessagesAsMarkdown,
    );
    // Whichever trigger is closer to the cursor is the one being typed, as in
    // `@bob:lo`, which is part of a user ID.
    if (query == null ||
        (_mentionQuery != null && query.start < _mentionStart)) {
      _setEmojiQuery(null);
      return;
    }
    if (_mentionQuery != null) {
      _setMentionQuery(null);
    }
    if (query == _dismissedEmojiQuery) {
      return;
    }
    _setEmojiQuery(query);
  }

  /// The IME may still turn `:thu` into something else, so the list waits
  /// for the commit, which updates the query again; an Esc stays in effect.
  void _hideEmojiSuggestionsWhileComposing() {
    if (_emojiQuery == null) {
      return;
    }
    setState(() {
      _emojiQuery = null;
      _emojiSuggestions = const [];
      _highlightedEmojiIndex = 0;
    });
  }

  void _setEmojiQuery(ShortcodeQuery? query) {
    _dismissedEmojiQuery = null;
    if (query == _emojiQuery) {
      return;
    }
    setState(() {
      _emojiQuery = query;
      _emojiSuggestions = _suggestEmoji(query);
      _highlightedEmojiIndex = 0;
    });
  }

  List<EmojiSuggestion> _suggestEmoji(ShortcodeQuery? query) => query == null
      ? const []
      : emojiSuggestions(
          query.query,
          recent: EmojiPreferences.instance.recentEmoji.value,
          packs: _imagePacks,
        );

  /// Packs or recent emoji changed under an open list.
  void _refreshEmojiSuggestions() {
    final query = _emojiQuery;
    if (!mounted || query == null) {
      return;
    }
    final suggestions = _suggestEmoji(query);
    if (listEquals(suggestions, _emojiSuggestions)) {
      return;
    }
    setState(() {
      _emojiSuggestions = suggestions;
      _highlightedEmojiIndex = 0;
    });
  }

  /// Loads the packs once [text] may hold a shortcode, typed or pasted.
  void _requestImagePacksFor(String text) {
    if (_imagePacksLoad != null || !mayContainShortcode(text)) {
      return;
    }
    _imagePacks = _ImagePackStore.instance.cached(widget.roomId) ?? const [];
    _imagePacksLoad = _loadImagePacks();
  }

  Future<List<ImagePack>> _loadImagePacks() async {
    final session = AccountSession.current;
    final List<ImagePack> packs;
    try {
      packs = await Hub.imagePacks(roomId: widget.roomId);
    } on HubException {
      // Completion and sending still have standard emoji and cached packs.
      return _imagePacks;
    }
    _ImagePackStore.instance.store(widget.roomId, packs, requestedIn: session);
    if (!mounted || !session.isCurrent) {
      return packs;
    }
    _imagePacks = packs;
    _refreshEmojiSuggestions();
    return packs;
  }

  /// The emoticons a `:shortcode:` can stand for: those of the packs, and
  /// those picked or restored from a draft or edit, which win.
  Map<String, String> _emoticonUrls(
    List<ImagePack> packs,
    Map<String, ImagePackImage> picked,
  ) => {
    for (final pack in packs.reversed)
      for (final image in pack.emoticons) image.shortcode: image.url,
    for (final emoticon in picked.values) emoticon.shortcode: emoticon.url,
  };

  void _moveEmojiHighlight(int delta) {
    final count = _emojiSuggestions.length;
    if (count == 0) {
      return;
    }
    setState(() {
      _highlightedEmojiIndex = (_highlightedEmojiIndex + delta) % count;
    });
  }

  void _selectHighlightedEmoji() {
    final suggestions = _emojiSuggestions;
    if (suggestions.isEmpty) {
      return;
    }
    _selectEmoji(
      suggestions[_highlightedEmojiIndex.clamp(0, suggestions.length - 1)],
    );
  }

  void _dismissEmojiSuggestions() {
    final query = _emojiQuery;
    if (query == null) {
      return;
    }
    _setEmojiQuery(null);
    _dismissedEmojiQuery = query;
  }

  void _selectEmoji(EmojiSuggestion suggestion) {
    final query = _emojiQuery;
    final selection = _textController.selection;
    final text = _textController.text;
    if (query == null ||
        _textController.value.isImeComposing ||
        !selection.isValid ||
        !selection.isCollapsed) {
      return;
    }
    final cursor = selection.baseOffset;
    if (cursor > text.length ||
        text.substring(query.start, cursor) != ':${query.query}') {
      return;
    }
    final insertion = _emojiInsertion(suggestion);
    _setEmojiQuery(null);
    _textController.value = TextEditingValue(
      text: text.replaceRange(query.start, cursor, insertion),
      selection: TextSelection.collapsed(
        offset: query.start + insertion.length,
      ),
    );
    _inputFocusNode.requestFocus();
  }

  /// Registers emoticons the way the picker inserts them.
  String _emojiInsertion(EmojiSuggestion suggestion) => switch (suggestion) {
    StandardEmojiSuggestion(:final entry) => entry.withSkinTone(
      AppSettingsScope.of(context).emojiSkinTone,
    ),
    CustomEmojiSuggestion(:final image) => _registerEmoticon(image),
  };

  String _registerEmoticon(ImagePackImage emoticon) {
    _emoticonsByShortcode[emoticon.shortcode] = emoticon;
    return ':${emoticon.shortcode}:';
  }

  /// Handles a `:shortcode:` whose closing colon was just typed: an emoticon
  /// of the packs is kept as typed, the way the picker inserts it, and a
  /// standard emoji replaces its shortcode. Returns whether the text was
  /// replaced, which notifies the listeners again.
  bool _completeTypedShortcode(String previousText) {
    final value = _textController.value;
    final selection = value.selection;
    if (value.isImeComposing ||
        value.text == _declinedShortcodeText ||
        !selection.isValid ||
        !selection.isCollapsed ||
        value.text.length != previousText.length + 1) {
      return false;
    }
    final cursor = selection.baseOffset;
    final text = value.text;
    if (cursor < 1 ||
        text[cursor - 1] != ':' ||
        text.replaceRange(cursor - 1, cursor, '') != previousText) {
      return false;
    }
    final formatted = _textController.formattedText;
    if (formatted.text != text) {
      return false;
    }
    final token = completedShortcodeBefore(
      formatted,
      cursor,
      markdown: _treatsMessagesAsMarkdown,
    );
    if (token == null ||
        _emoticonsByShortcode.containsKey(token.shortcode) ||
        customEmoticon(_imagePacks, token.shortcode) != null) {
      return false;
    }
    final standard = EmojiShortcodeIndex.standardEmoji(token.shortcode);
    if (standard == null) {
      return false;
    }
    final emoji = standard.withSkinTone(
      AppSettingsScope.of(context).emojiSkinTone,
    );
    final convertedText = text.replaceRange(token.start, token.end, emoji);
    _lastShortcodeConversion = (before: value, afterText: convertedText);
    _textController.value = TextEditingValue(
      text: convertedText,
      selection: TextSelection.collapsed(offset: token.start + emoji.length),
    );
    return true;
  }

  /// Turns the emoji that a typed shortcode just became back into the
  /// shortcode, as its own undo step; false when the latest change was
  /// something else, which the text field undoes itself.
  bool _undoShortcodeConversion() {
    final conversion = _lastShortcodeConversion;
    if (conversion == null || _textController.text != conversion.afterText) {
      return false;
    }
    _lastShortcodeConversion = null;
    _declinedShortcodeText = conversion.before.text;
    _isUndoingShortcodeConversion = true;
    try {
      // The field's history coalesces the shortcode with its emoji; undoing
      // there first drops the emoji from it, so the next undo goes on to
      // what was typed before.
      _composerUndoController.undo();
      _textController.value = conversion.before;
    } finally {
      _isUndoingShortcodeConversion = false;
    }
    return true;
  }

  Future<void> _applyFormatAction(FormatAction action) {
    return applyFormatAction(
      context,
      _textController,
      action,
      focusNode: _inputFocusNode,
    );
  }

  /// Takes what the composer holds now and composes it once the image packs
  /// that its shortcodes may need are loaded, while the composer is already
  /// cleared. Every send waits for the same load, so they stay in order.
  Future<ComposedMessage> Function() _messageComposition([
    FormattedText? text,
  ]) {
    text ??= _textController.formattedText;
    final mentions = List.of(_mentionEntries);
    final picked = Map.of(_emoticonsByShortcode);
    final markdown = _treatsMessagesAsMarkdown;
    _requestImagePacksFor(text.text);
    final packsLoad = _imagePacksLoad;
    final packs = _imagePacks;
    final composed = text;
    return () async => composeMessage(
      composed,
      mentions: mentions,
      emoticonUrlsByShortcode: _emoticonUrls(
        packsLoad == null ? packs : await packsLoad,
        picked,
      ),
      markdown: markdown,
    );
  }

  void _submitComposeAction() {
    if (_editingMessage != null) {
      _submitMessageEdit();
      return;
    }

    if (_pendingVoiceRecording != null) {
      unawaited(_sendPendingVoiceRecording());
      return;
    }

    _sendMessage();
  }

  void _sendMessage() {
    final rawText = _textController.text.trim();
    if (rawText.isEmpty) {
      return;
    }

    _returnToLive();
    final emote = emoteCommandText(_textController.formattedText);
    final composition = _messageComposition(emote);
    final replyToEventId = _replyingToMessage?.eventId;
    unawaited(
      _sendComposerContent(() async {
        final processed = await composition();
        await Hub.sendMessage(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          body: processed.body,
          formattedBody: processed.formattedBody,
          mentions: processed.mentionUserIds,
          replyToEventId: replyToEventId,
          isEmote: emote != null,
        );
        EmojiPreferences.instance.recordMessage(rawText);
      }, context.l10n.chatRoomSendMessageFailed),
    );
    _inputFocusNode.requestFocus();
  }

  void _submitMessageEdit() {
    final message = _editingMessage;
    final eventId = message?.eventId;
    final rawText = _textController.text.trim();
    if (message == null ||
        eventId == null ||
        (rawText.isEmpty && !message.hasAttachment)) {
      return;
    }

    if (_textController.formattedText.trimmed() != _editingOriginalText) {
      final composition = _messageComposition();
      final focusedEventId = _focusedTimeline?.focusedEventId;
      unawaited(
        _sendComposerContent(() async {
          final processed = await composition();
          await Hub.editMessage(
            roomId: widget.roomId,
            threadRootEventId: widget.threadRootEventId,
            focusedEventId: focusedEventId,
            eventId: eventId,
            body: processed.body,
            formattedBody: processed.formattedBody,
            mentions: processed.mentionUserIds,
          );
        }, context.l10n.chatRoomEditMessageFailed),
      );
    } else {
      _drafts.controller.closeEdit();
    }
    _inputFocusNode.requestFocus();
  }

  /// Replies to [message]; with [quotedText], the part of it the user
  /// selected, the composer starts with a quote of that part.
  void _replyToMessage(ChatMessage message, {String? quotedText}) {
    if (message.eventId == null) {
      return;
    }

    _drafts.controller.closeEdit();
    setState(() {
      _replyingToMessage = message;
      _unresolvedDraftTargetEventId = null;
    });
    if (quotedText != null && quotedText.trim().isNotEmpty) {
      _textController.formattedText = quoteInFront(
        FormattedText(quotedText),
        _textController.formattedText,
      );
    }
    _reportComposerChange();
    _inputFocusNode.requestFocus();
  }

  void _editMessage(ChatMessage message) {
    final eventId = message.eventId;
    if (eventId == null || !message.canEdit) {
      return;
    }

    _discardPendingVoiceRecording();
    _editTargetMessage = message;
    _drafts.controller.startEdit(_editDraftOf(message, eventId));
    _inputFocusNode.requestFocus();
  }

  ComposerDraft _editDraftOf(ChatMessage message, String eventId) =>
      ComposerDraft(
        plainText: message.body,
        htmlText: message.formattedBody,
        target: ComposerDraftTarget.edit(eventId),
      );

  void _cancelReply() {
    _clearReplyTarget();
    _inputFocusNode.requestFocus();
  }

  void _clearReplyTarget() {
    setState(() {
      _replyingToMessage = null;
      _unresolvedDraftTargetEventId = null;
    });
    _reportComposerChange();
  }

  /// Media are sent as replies of their own, so the composer stops replying
  /// to [replyToEventId] once one went out; a reply picked meanwhile, e.g.
  /// in another room, is kept.
  @override
  void _endReplyAfterSending(String? replyToEventId) {
    if (!mounted ||
        replyToEventId == null ||
        _replyingToMessage?.eventId != replyToEventId) {
      return;
    }
    _clearReplyTarget();
  }

  void _cancelEdit() {
    _drafts.controller.closeEdit();
    _inputFocusNode.requestFocus();
  }

  /// Edits and restored drafts come back as HTML, so emoticons already in it
  /// must be known again or they would degrade to plain shortcodes.
  void _rememberEmoticonsIn(String? formattedBody) {
    if (formattedBody == null) {
      return;
    }
    final shortcodePattern = RegExp(r'^:([^:\s]+):$');
    for (final image
        in _MessageMarkupCache.instance.obtain(formattedBody).inlineImages) {
      final shortcode = shortcodePattern.firstMatch(image.alt)?.group(1);
      if (image.isEmoticon && shortcode != null) {
        _emoticonsByShortcode[shortcode] = ImagePackImage(
          shortcode: shortcode,
          url: image.url,
          isSticker: false,
        );
      }
    }
  }

  Future<void> _openImagePackPicker() async {
    final selection = await showModalBottomSheet<_ImagePackSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) => _ImagePackPickerSheet(
        roomId: widget.roomId,
        imagePicker: _imagePicker,
        canSendStickers: _editingMessage == null,
      ),
    );
    if (!mounted) {
      return;
    }
    if (_imagePacksLoad != null) {
      _imagePacks =
          _ImagePackStore.instance.cached(widget.roomId) ?? _imagePacks;
    }
    if (selection == null) {
      return;
    }
    switch (selection.tab) {
      case _ImagePackPickerTab.stickers:
        _sendSticker(selection.image);
      case _ImagePackPickerTab.emoticons:
        _insertEmoticon(selection.image);
    }
  }

  void _sendSticker(ImagePackImage sticker) {
    final replyToEventId = _replyingToMessage?.eventId;
    _returnToLive();
    unawaited(
      _runRoomCommand(
        () => Hub.sendSticker(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          image: sticker,
          replyToEventId: replyToEventId,
        ),
        context.l10n.chatRoomSendStickerFailed,
      ),
    );
    _endReplyAfterSending(replyToEventId);
  }

  void _insertEmoticon(ImagePackImage emoticon) {
    final text = _textController.text;
    final selection = _textController.selection;
    final start = selection.isValid ? selection.start : text.length;
    final end = selection.isValid ? selection.end : text.length;
    final shortcode = _registerEmoticon(emoticon);
    // Right after a word, as in `hi:blobcat:`, a shortcode is plain text.
    final insertion =
        canOpenShortcode(text.replaceRange(start, end, shortcode), start)
        ? shortcode
        : ' $shortcode';
    _textController.value = TextEditingValue(
      text: text.replaceRange(start, end, insertion),
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    _inputFocusNode.requestFocus();
  }
}
