import 'dart:async';
import 'dart:collection';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/pages/chat_room/composer_completion.dart';
import 'package:meteor/pages/chat_room/composer_key_handler.dart';
import 'package:meteor/pages/chat_room/emoji_completion.dart';
import 'package:meteor/pages/chat_room/mention_suggestion.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/room_command.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/formatting/message_quote.dart';
import 'package:meteor/services/formatting/shortcodes.dart';
import 'package:meteor/services/formatting/slash_commands.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/typing_notice_sender.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

/// What a [ChatComposer] needs from the page it composes for.
abstract interface class ChatComposerHost {
  VoiceRecorder get voiceRecorder;
  void returnToLive();
  bool editLastOwnMessage();
  List<ChatMessage> get timelineMessages;
  ChatTimelineSource? get focusedTimeline;
  List<RoomMember> get roomMembers;
  bool get roomMembersLoaded;
  bool get canNotifyRoom;
  Future<void> requestRoomMembers();
  void takeSharedFilesAfterFrame();
}

/// The composer of a chat room: its text and drafts, mentions, emoticons,
/// and the message it replies to or edits, and sending what it holds.
class ChatComposer extends ChangeNotifier {
  ChatComposer(
    this._host, {
    required this.context,
    required this.roomId,
    required this.threadRootEventId,
  }) : _typingNotices = TypingNoticeSender(roomId) {
    textController.addListener(_onTextChanged);
    EmojiPreferences.instance.recentEmoji.addListener(_refreshEmojiSuggestions);
    inputFocusNode = FocusNode(
      onKeyEvent: ComposerKeyHandler(
        controller: textController,
        onSend: submit,
        onFormatAction: (action) => unawaited(applyFormat(action)),
        onCancel: _cancelReplyOrEdit,
        enterAction: (event) => messageEnterActionIn(context, event),
        onUndo: _undoShortcodeConversion,
        suggestions: ComposerSuggestionKeys(
          isShown: () => _showsComposerSuggestions,
          onMoveHighlight: _moveSuggestionHighlight,
          onPickHighlighted: _pickHighlightedSuggestion,
          onDismiss: _dismissComposerSuggestions,
        ),
        onEditLastMessage: _host.editLastOwnMessage,
      ).handle,
    );
    inputFocusNode.addListener(_prepareEmojiCompletion);
    _imagePackChanges = HubEvents.imagePacksChanged.listen(_reloadImagePacks);
    _drafts = _attachDrafts();
  }

  final ChatComposerHost _host;
  final BuildContext context;
  final String roomId;
  final String? threadRootEventId;

  VoiceRecorder get _voiceRecorder => _host.voiceRecorder;
  void _returnToLive() => _host.returnToLive();
  List<ChatMessage> get _timelineMessages => _host.timelineMessages;
  ChatTimelineSource? get _focusedTimeline => _host.focusedTimeline;
  List<RoomMember> get _roomMembers => _host.roomMembers;
  bool get _roomMembersLoaded => _host.roomMembersLoaded;
  bool get _canNotifyRoom => _host.canNotifyRoom;
  Future<void> _requestRoomMembers() => _host.requestRoomMembers();

  void _update(VoidCallback change) {
    change();
    notifyListeners();
  }

  final FormattingTextEditingController textController =
      FormattingTextEditingController();

  late final FocusNode inputFocusNode;

  /// The text field's undo history, which [_undoShortcodeConversion] steps
  /// back in.
  final UndoHistoryController undoController = UndoHistoryController();

  final TypingNoticeSender _typingNotices;

  /// Why the content the composer got back could not be queued.
  String? _sendFailure;
  String? get sendFailure => _sendFailure;

  ChatMessage? _replyingToMessage;
  ChatMessage? get replyingToMessage => _replyingToMessage;
  ChatMessage? _editingMessage;
  ChatMessage? get editingMessage => _editingMessage;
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
  bool get isShowingPendingEdit => _isShowingPendingEdit;

  /// The message just picked for editing, which may not be loaded.
  ChatMessage? _editTargetMessage;

  final List<MentionTarget> _mentionEntries = [];
  final Map<String, ImagePackImage> _emoticonsByShortcode = {};

  /// The `@` being typed, at `start`, and the members it suggests, after
  /// `@room` when the user may notify the whole room.
  late final ComposerCompletion<({int start, String query}), MentionSuggestion>
  mentions = ComposerCompletion(_suggestMentions);

  /// The `:shortcode` being typed and the emoji it suggests, computed as the
  /// text changes rather than while building.
  late final ComposerCompletion<ShortcodeQuery, EmojiSuggestion> emoji =
      ComposerCompletion(_suggestEmoji);

  /// The command name being typed after a slash that starts the message.
  final ComposerCompletion<String, SlashCommand> commands = ComposerCompletion(
    slashCommandSuggestions,
  );

  /// The image packs of this room, loaded once the text may hold a
  /// shortcode; sending waits for [_imagePacksLoad] so that no emoticon of
  /// them goes out as plain text.
  List<ImagePack> _imagePacks = const [];
  Future<List<ImagePack>>? _imagePacksLoad;

  /// Counts pack loads, so that one that was overtaken changes nothing.
  int _imagePackLoads = 0;
  late final StreamSubscription<String?> _imagePackChanges;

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

  /// Follows the settings and shows the draft once the page's dependencies
  /// are there; showing a draft may resolve its target with localized text.
  void didChangeDependencies() {
    _typingNotices.isEnabled =
        AppSettingsScope.maybeOf(context)?.sendTypingNotifications ?? true;
    if (!_hasShownInitialDraft) {
      _hasShownInitialDraft = true;
      _showDrafts();
    }
  }

  @override
  void dispose() {
    _detachDrafts();
    unawaited(_imagePackChanges.cancel());
    _typingNotices.stop();
    EmojiPreferences.instance.recentEmoji.removeListener(
      _refreshEmojiSuggestions,
    );
    textController.dispose();
    undoController.dispose();
    inputFocusNode.removeListener(_prepareEmojiCompletion);
    inputFocusNode.dispose();
    super.dispose();
  }

  bool _cancelReplyOrEdit() {
    if (_editingMessage != null) {
      cancelEdit();
      return true;
    }
    if (_replyingToMessage != null) {
      cancelReply();
      return true;
    }
    return false;
  }

  void _onTextChanged() {
    final previousText = _previousComposerText;
    final text = textController.text;
    _previousComposerText = text;
    if (!_isShowingDraft && text != previousText) {
      _clearSendFailure();
    }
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
    _updateCommandQuery();
    if (_isShowingDraft) {
      _typingNotices.reset(textController.text);
    } else {
      _typingNotices.composerChanged(textController.text);
    }
    _reportComposerChange();
  }

  ComposerDraftAttachment _attachDrafts() {
    final attachment = ComposerDraftRegistry.instance.attach(
      roomId,
      threadRootEventId,
      isComposerBusy: () =>
          _voiceRecorder.pending != null || _voiceRecorder.isRecording,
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
    if (!context.mounted) {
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
      _update(() => _isShowingPendingEdit = drafts.hasPendingEdit);
    }
    _editTargetMessage = null;
  }

  ComposerDraft _composerDraft() {
    final editEventId = _editingMessage?.eventId;
    final replyEventId = _replyingToMessage?.eventId;
    return composerDraftOf(
      textController.formattedText,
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

  void resumePendingEdit() {
    _voiceRecorder.discardPending();
    _drafts.controller.resumeEdit();
    inputFocusNode.requestFocus();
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
    final endsEdit = _editingMessage != null && !isEditing;
    _update(() {
      mentions.update(null);
      emoji.update(null);
      commands.update(null);
      _replyingToMessage = isEditing ? null : resolvedTarget;
      _editingMessage = isEditing ? resolvedTarget : null;
      _editingOriginalText = isEditing && _unresolvedDraftTargetEventId == null
          ? _editableTextOf(resolvedTarget!)
          : null;
    });
    if (_unresolvedDraftTargetEventId case final eventId?) {
      unawaited(_fetchDraftTargetPreview(eventId));
    }
    if (endsEdit) {
      _host.takeSharedFilesAfterFrame();
    }
  }

  /// Fills the composer the same way for drafts and for message edits.
  void _loadComposerContent(ImportedMessage content, String? formattedBody) {
    _mentionEntries.clear();
    for (final mention in content.mentions) {
      _addMentionEntry(mention.userId, mention.displayName);
    }
    // HTML gives `@room` no markup of its own; where it stands as a mention,
    // it was one when the draft or the edited message was written.
    const room = MentionTarget.room();
    if (findMentionTokens(content.text.text, const [room]).isNotEmpty) {
      _addMentionTarget(room);
    }
    _emoticonsByShortcode.clear();
    _rememberEmoticonsIn(formattedBody);
    _lastShortcodeConversion = null;
    _declinedShortcodeText = null;
    textController.formattedText = content.text;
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
      preview = await Hub.roomEventPreview(roomId, eventId);
    } on HubException {
      return;
    }
    if (!context.mounted ||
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
        content: preview.preview.isEmote ? TextContent.emote : TextContent.text,
        timestamp: preview.timestamp,
        isMe: false,
      ),
      isResolved: false,
    );
  }

  /// Swaps the stand-in of a restored draft's target for the timeline's
  /// message once it has been loaded.
  void resolveDraftTargetFromTimeline() {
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
    _update(() {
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
    final text = textController.text;
    final selection = textController.selection;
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
    _requestRoomMembers();
    _setMentionQuery((start: atIndex, query: query));
  }

  /// Sends what the composer shows and clears it. The draft controller keeps
  /// the content until the message is queued, and takes it back when that
  /// fails, whether or not this page is still open. Such a failure leaves no
  /// local echo, and text that merely comes back does not say why, so the
  /// reason stays next to the composer until the text changes or the next
  /// send. What fails after being queued shows on its own bubble instead.
  Future<void> _sendComposerContent(
    Future<void> Function() command,
    String failureMessage,
  ) async {
    _reportComposerChange();
    _typingNotices.stop();
    _clearSendFailure();
    final send = _drafts.controller.beginSend();
    try {
      await command();
    } on HubException catch (error) {
      send.failed();
      if (!context.mounted) return;
      final message = hubErrorMessage(context.l10n, failureMessage, error);
      _update(() => _sendFailure = message);
      return;
    }
    send.succeeded();
  }

  void _clearSendFailure() {
    if (_sendFailure != null) {
      _update(() => _sendFailure = null);
    }
  }

  void _setMentionQuery(({int start, String query})? query) =>
      _updateCompletion(mentions, query);

  /// Applies [query] to [completion], rebuilding when its list changed.
  void _updateCompletion<Q extends Object>(
    ComposerCompletion<Q, Object?> completion,
    Q? query,
  ) {
    if (completion.update(query)) {
      notifyListeners();
    }
  }

  List<MentionSuggestion> _suggestMentions(
    ({int start, String query}) mention,
  ) {
    if (!_roomMembersLoaded) {
      return const [];
    }
    final lowerQuery = mention.query.toLowerCase();
    final members = _roomMembers
        .where((member) {
          if (member.isCurrentUser) return false;
          return member.displayName.toLowerCase().contains(lowerQuery) ||
              member.userId.toLowerCase().contains(lowerQuery);
        })
        .take(5)
        .map(MemberMentionSuggestion.new);
    return [
      if (_canNotifyRoom && roomMentionKeyword.startsWith(lowerQuery))
        const RoomMentionSuggestion(),
      ...members,
    ];
  }

  /// The room members were loaded under an open @mention.
  void refreshMentionSuggestions() {
    if (mentions.refresh()) {
      notifyListeners();
    }
  }

  void selectMention(MentionSuggestion suggestion) {
    final target = switch (suggestion) {
      RoomMentionSuggestion() => const MentionTarget.room(),
      MemberMentionSuggestion(:final member) => MentionTarget(
        userId: member.userId,
        displayName: member.displayName.isNotEmpty
            ? member.displayName
            : member.userId,
      ),
    };
    final text = textController.text;
    final selection = textController.selection;
    if (!selection.isValid || !selection.isCollapsed) {
      return;
    }
    final cursor = selection.baseOffset;
    final beforeCursor = text.substring(0, cursor);
    final atIndex = beforeCursor.lastIndexOf('@');
    if (atIndex < 0) {
      return;
    }
    final replacement = '@${target.displayName} ';
    final newText =
        text.substring(0, atIndex) + replacement + text.substring(cursor);
    textController.text = newText;
    textController.selection = TextSelection.collapsed(
      offset: atIndex + replacement.length,
    );
    _addMentionTarget(target);
    _setMentionQuery(null);
    inputFocusNode.requestFocus();
  }

  void mentionSender(ChatMessage message) {
    final displayName = message.senderName.isNotEmpty
        ? message.senderName
        : message.senderId;
    final text = textController.text;
    final selection = textController.selection;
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
    textController.text = newText;
    final newCursor = cursor + insertion.length;
    textController.selection = TextSelection.collapsed(offset: newCursor);
    _addMentionEntry(message.senderId, displayName);
    _setMentionQuery(null);
    inputFocusNode.requestFocus();
  }

  void _addMentionEntry(String userId, String displayName) => _addMentionTarget(
    MentionTarget(userId: userId, displayName: displayName),
  );

  void _addMentionTarget(MentionTarget target) {
    for (final entry in _mentionEntries) {
      if (entry.userId == target.userId && entry.isRoom == target.isRoom) {
        return;
      }
    }
    _mentionEntries.add(target);
    _reportComposerChange();
  }

  /// The list shown above the composer; at most one is, the first of
  /// these with suggestions.
  ComposerCompletion<Object, Object?>? get _shownCompletion =>
      [commands, emoji, mentions].where((c) => c.isShown).firstOrNull;

  bool get _showsComposerSuggestions => _shownCompletion != null;

  void _moveSuggestionHighlight(int delta) {
    if (_shownCompletion?.moveHighlight(delta) ?? false) {
      notifyListeners();
    }
  }

  void _pickHighlightedSuggestion() {
    switch (_shownCompletion?.highlighted) {
      case final SlashCommand command:
        selectCommand(command);
      case final EmojiSuggestion emoji:
        selectEmoji(emoji);
      case final MentionSuggestion mention:
        selectMention(mention);
    }
  }

  void _dismissComposerSuggestions() {
    if (_shownCompletion?.dismiss() ?? false) {
      notifyListeners();
    }
  }

  /// Commands are offered only for a new message, while the slash that
  /// starts it is followed by the name being typed.
  void _updateCommandQuery() {
    // The IME may still turn the name into something else, so the list
    // waits for the commit; an Esc stays in effect.
    if (textController.value.isImeComposing) {
      if (commands.hide()) {
        notifyListeners();
      }
      return;
    }
    final selection = textController.selection;
    if (_editingMessage != null ||
        !selection.isValid ||
        !selection.isCollapsed) {
      _updateCompletion(commands, null);
      return;
    }
    _updateCompletion(
      commands,
      slashCommandQueryAt(textController.text, selection.baseOffset),
    );
  }

  void selectCommand(SlashCommand command) {
    final query = commands.query;
    final selection = textController.selection;
    final text = textController.text;
    if (query == null ||
        textController.value.isImeComposing ||
        !selection.isValid ||
        !selection.isCollapsed ||
        selection.baseOffset != query.length + 1) {
      return;
    }
    final rest = text.substring(selection.baseOffset);
    // The name ends the slash command query, so the rest is empty or starts
    // with whitespace; the cursor goes past the space the argument follows.
    final insertion = rest.isEmpty ? '${command.trigger} ' : command.trigger;
    _updateCompletion(commands, null);
    textController.value = TextEditingValue(
      text: insertion + rest,
      selection: TextSelection.collapsed(offset: command.trigger.length + 1),
    );
    inputFocusNode.requestFocus();
  }

  void _prepareEmojiCompletion() {
    if (inputFocusNode.hasFocus) {
      unawaited(EmojiShortcodeIndex.prepare());
    }
  }

  bool get _treatsMessagesAsMarkdown =>
      AppSettingsScope.of(context).treatMessagesAsMarkdown;

  void _updateEmojiQuery() {
    if (textController.value.isImeComposing) {
      _hideEmojiSuggestionsWhileComposing();
      return;
    }
    final selection = textController.selection;
    final formatted = textController.formattedText;
    if (!selection.isValid ||
        !selection.isCollapsed ||
        formatted.text != textController.text) {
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
    final mention = mentions.query;
    if (query == null || (mention != null && query.start < mention.start)) {
      _setEmojiQuery(null);
      return;
    }
    if (mention != null) {
      _setMentionQuery(null);
    }
    _setEmojiQuery(query);
  }

  /// The IME may still turn `:thu` into something else, so the list waits
  /// for the commit, which updates the query again; an Esc stays in effect.
  void _hideEmojiSuggestionsWhileComposing() {
    if (emoji.hide()) {
      notifyListeners();
    }
  }

  void _setEmojiQuery(ShortcodeQuery? query) => _updateCompletion(emoji, query);

  List<EmojiSuggestion> _suggestEmoji(ShortcodeQuery query) => emojiSuggestions(
    query.query,
    recent: EmojiPreferences.instance.recentEmoji.value,
    packs: _imagePacks,
  );

  /// Packs or recent emoji changed under an open list.
  void _refreshEmojiSuggestions() {
    if (context.mounted && emoji.refresh()) {
      notifyListeners();
    }
  }

  /// Loads the packs once [text] may hold a shortcode, typed or pasted.
  void _requestImagePacksFor(String text) {
    if (_imagePacksLoad != null || !mayContainShortcode(text)) {
      return;
    }
    _imagePacks = ImagePackStore.instance.cached(roomId) ?? const [];
    _imagePacksLoad = _loadImagePacks();
  }

  /// Sync changed packs in [changedRoomId], or in every room for `null`;
  /// only packs already loaded are kept up to date, the others load when a
  /// shortcode is first typed. Sending keeps the packs at hand rather than
  /// waiting for the reload.
  void _reloadImagePacks(String? changedRoomId) {
    if (_imagePacksLoad != null &&
        packChangeConcerns(changedRoomId, roomId, _imagePacks)) {
      unawaited(_loadImagePacks());
    }
  }

  Future<List<ImagePack>> _loadImagePacks() async {
    final session = AccountSession.current;
    final load = ++_imagePackLoads;
    final List<ImagePack> packs;
    try {
      packs = await Hub.imagePacks(roomId: roomId);
    } on HubException {
      // Completion and sending still have standard emoji and cached packs.
      return _imagePacks;
    }
    if (load != _imagePackLoads) {
      return packs;
    }
    ImagePackStore.instance.store(roomId, packs, requestedIn: session);
    if (!context.mounted || !session.isCurrent) {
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

  void selectEmoji(EmojiSuggestion suggestion) {
    final query = emoji.query;
    final selection = textController.selection;
    final text = textController.text;
    if (query == null ||
        textController.value.isImeComposing ||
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
    textController.value = TextEditingValue(
      text: text.replaceRange(query.start, cursor, insertion),
      selection: TextSelection.collapsed(
        offset: query.start + insertion.length,
      ),
    );
    inputFocusNode.requestFocus();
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
    final value = textController.value;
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
    final formatted = textController.formattedText;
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
    textController.value = TextEditingValue(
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
    if (conversion == null || textController.text != conversion.afterText) {
      return false;
    }
    _lastShortcodeConversion = null;
    _declinedShortcodeText = conversion.before.text;
    _isUndoingShortcodeConversion = true;
    try {
      // The field's history coalesces the shortcode with its emoji; undoing
      // there first drops the emoji from it, so the next undo goes on to
      // what was typed before.
      undoController.undo();
      textController.value = conversion.before;
    } finally {
      _isUndoingShortcodeConversion = false;
    }
    return true;
  }

  Future<void> applyFormat(FormatAction action) {
    return applyFormatAction(
      context,
      textController,
      action,
      focusNode: inputFocusNode,
    );
  }

  /// Takes what the composer holds now and composes it once the image packs
  /// that its shortcodes may need are loaded, while the composer is already
  /// cleared. Every send waits for the same load, so they stay in order.
  Future<ComposedMessage> Function() _messageComposition([
    FormattedText? text,
    bool? markdownOverride,
  ]) {
    text ??= textController.formattedText;
    final mentions = List.of(_mentionEntries);
    final picked = Map.of(_emoticonsByShortcode);
    final markdown = markdownOverride ?? _treatsMessagesAsMarkdown;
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

  void submit() {
    if (_editingMessage != null) {
      _submitMessageEdit();
      return;
    }

    if (_voiceRecorder.stage == VoiceRecordingStage.locked) {
      unawaited(_voiceRecorder.finishAndSend());
      return;
    }

    if (_voiceRecorder.pending != null) {
      unawaited(_voiceRecorder.sendPending());
      return;
    }

    _sendMessage();
  }

  void _sendMessage() {
    final rawText = textController.text.trim();
    if (rawText.isEmpty) {
      return;
    }

    _returnToLive();
    final command = parseSlashCommand(textController.formattedText);
    final composition = _messageComposition(command.text, command.markdown);
    final replyToEventId = _replyingToMessage?.eventId;
    unawaited(
      _sendComposerContent(() async {
        final processed = applySlashCommand(command, await composition());
        await Hub.sendMessage(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
          body: processed.body,
          formattedBody: processed.formattedBody,
          mentions: processed.mentionUserIds,
          mentionsRoom: processed.mentionsRoom,
          replyToEventId: replyToEventId,
          isEmote: command.isEmote,
        );
        EmojiPreferences.instance.recordMessage(rawText);
      }, context.l10n.chatRoomSendMessageFailed),
    );
    inputFocusNode.requestFocus();
  }

  void _submitMessageEdit() {
    final message = _editingMessage;
    final eventId = message?.eventId;
    final rawText = textController.text.trim();
    if (message == null ||
        eventId == null ||
        (rawText.isEmpty && !message.hasAttachment)) {
      return;
    }

    if (textController.formattedText.trimmed() != _editingOriginalText) {
      final composition = _messageComposition();
      final focusedEventId = _focusedTimeline?.focusedEventId;
      unawaited(
        _sendComposerContent(() async {
          final processed = await composition();
          await Hub.editMessage(
            roomId: roomId,
            threadRootEventId: threadRootEventId,
            focusedEventId: focusedEventId,
            eventId: eventId,
            body: processed.body,
            formattedBody: processed.formattedBody,
            mentions: processed.mentionUserIds,
            mentionsRoom: processed.mentionsRoom,
          );
        }, context.l10n.chatRoomEditMessageFailed),
      );
    } else {
      _drafts.controller.closeEdit();
    }
    inputFocusNode.requestFocus();
  }

  /// Replies to [message]; with [quotedText], the part of it the user
  /// selected, the composer starts with a quote of that part.
  void replyTo(ChatMessage message, {String? quotedText}) {
    if (message.eventId == null) {
      return;
    }

    _drafts.controller.closeEdit();
    _update(() {
      _replyingToMessage = message;
      _unresolvedDraftTargetEventId = null;
    });
    if (quotedText != null && quotedText.trim().isNotEmpty) {
      textController.formattedText = quoteInFront(
        FormattedText(quotedText),
        textController.formattedText,
      );
    }
    _reportComposerChange();
    inputFocusNode.requestFocus();
  }

  void edit(ChatMessage message) {
    final eventId = message.eventId;
    if (eventId == null || !message.canEdit) {
      return;
    }

    _voiceRecorder.discardPending();
    _editTargetMessage = message;
    _drafts.controller.startEdit(_editDraftOf(message, eventId));
    inputFocusNode.requestFocus();
  }

  ComposerDraft _editDraftOf(ChatMessage message, String eventId) =>
      ComposerDraft(
        plainText: message.body,
        htmlText: message.formattedBody,
        target: ComposerDraftTarget.edit(eventId),
      );

  void cancelReply() {
    _clearReplyTarget();
    inputFocusNode.requestFocus();
  }

  void _clearReplyTarget() {
    _update(() {
      _replyingToMessage = null;
      _unresolvedDraftTargetEventId = null;
    });
    _reportComposerChange();
  }

  /// Media are sent as replies of their own, so the composer stops replying
  /// to [replyToEventId] once one went out; a reply picked meanwhile, e.g.
  /// in another room, is kept.
  void endReplyAfterSending(String? replyToEventId) {
    if (!context.mounted ||
        replyToEventId == null ||
        _replyingToMessage?.eventId != replyToEventId) {
      return;
    }
    _clearReplyTarget();
  }

  /// Shows the message being written; the edit shown so far waits as
  /// pending.
  void setEditAside() => _drafts.controller.setEditAside();

  void cancelEdit() {
    _clearSendFailure();
    _drafts.controller.closeEdit();
    inputFocusNode.requestFocus();
  }

  /// Edits and restored drafts come back as HTML, so emoticons already in it
  /// must be known again or they would degrade to plain shortcodes.
  void _rememberEmoticonsIn(String? formattedBody) {
    if (formattedBody == null) {
      return;
    }
    final shortcodePattern = RegExp(r'^:([^:\s]+):$');
    for (final image in inlineImagesOf(formattedBody)) {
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

  Future<void> openImagePackPicker() async {
    final selection = await showModalBottomSheet<ImagePackSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) => ImagePackPickerSheet(
        roomId: roomId,
        imagePicker: _imagePicker,
        canSendStickers: _editingMessage == null,
      ),
    );
    if (!context.mounted) {
      return;
    }
    if (_imagePacksLoad != null) {
      _imagePacks = ImagePackStore.instance.cached(roomId) ?? _imagePacks;
    }
    if (selection == null) {
      return;
    }
    switch (selection.tab) {
      case ImagePackPickerTab.stickers:
        _sendSticker(selection.image);
      case ImagePackPickerTab.emoticons:
        _insertEmoticon(selection.image);
    }
  }

  void _sendSticker(ImagePackImage sticker) {
    final replyToEventId = _replyingToMessage?.eventId;
    _returnToLive();
    unawaited(
      runRoomCommand(
        context,
        () => Hub.sendSticker(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
          image: sticker,
          replyToEventId: replyToEventId,
        ),
        context.l10n.chatRoomSendStickerFailed,
        kind: ErrorVisibility.essential,
      ),
    );
    endReplyAfterSending(replyToEventId);
  }

  void _insertEmoticon(ImagePackImage emoticon) {
    final text = textController.text;
    final selection = textController.selection;
    final start = selection.isValid ? selection.start : text.length;
    final end = selection.isValid ? selection.end : text.length;
    final shortcode = _registerEmoticon(emoticon);
    // Right after a word, as in `hi:blobcat:`, a shortcode is plain text.
    final insertion =
        canOpenShortcode(text.replaceRange(start, end, shortcode), start)
        ? shortcode
        : ' $shortcode';
    textController.value = TextEditingValue(
      text: text.replaceRange(start, end, insertion),
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    inputFocusNode.requestFocus();
  }
}
