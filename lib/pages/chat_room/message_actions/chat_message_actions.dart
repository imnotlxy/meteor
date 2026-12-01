import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_edit_history.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/trimmed_text.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/media/file_download.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/room_command.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/formatting/message_quote.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor_files/meteor_files.dart';

part 'message_menu.dart';

/// What [ChatMessageActions] ask of the page.
abstract interface class ChatMessageActionsEffects implements RoomReports {
  /// Reports that still reach the user once the page has gone, for what
  /// goes on after the menu that started it closed.
  RoomReports get lastingReports;

  /// Whether nothing covers the page, so that keys are meant for it.
  bool get isOnTopRoute;

  /// What the button that confirms where a file is saved says.
  String get saveLabel;

  /// The line that starts the quote of a message answered in private.
  String privateReplyQuoteHeader(String senderName, String roomName);

  /// What stands for [message] where its text is empty.
  String previewTextOf(ChatMessage message);

  void openThread(String rootEventId, {bool focusComposer});

  /// Opens the profile of [userId]. [isFromDirectChat] is asked whenever
  /// the profile builds, as the other member of a direct chat may leave or
  /// come back while their profile is open.
  void openUserProfile({
    required String userId,
    required String displayName,
    required String? avatarUrl,
    required bool Function() isFromDirectChat,
  });

  /// Opens the gallery at [images]' [initialIndex] out of [thumbnails].
  void openImageGallery(
    List<GalleryImageItem> images, {
    required int initialIndex,
    required GalleryThumbnails thumbnails,
  });
  Future<bool> confirmEndPoll();

  /// Asks for a poll that [onSend] sends; null when cancelled.
  Future<PollDraft?> createPoll({
    required Future<void> Function(PollDraft draft) onSend,
  });
  Future<void> editPoll({
    required ValueListenable<ChatPoll?> poll,
    required Future<PollEditOutcome> Function(PollDraft draft) onSave,
  });

  /// Lets the user pick where [messages] go; returns what to tell them
  /// once they went, null when nothing was forwarded.
  Future<String?> forwardMessages(List<ChatMessage> messages);
  void showForwardSummary(String summary);
  Future<bool> confirmDeletion({int count = 1});

  /// Of [total] messages the user deleted at once, [failed] are still there.
  void reportDeletionFailures({required int total, required int failed});

  /// Null when cancelled, empty when reported without a reason.
  Future<String?> askReportReason();
  Future<void> showEditHistory({
    required ChatMessage? pendingEdit,
    required Future<MessageEditHistory> Function() load,
    required ValueChanged<String> onOpenProfile,
  });
  Future<void> showEventSource(String eventId);

  /// Shows the text of [message] for selecting parts of it; [onReply]
  /// replies with a quote of the selected part.
  Future<void> showTextSelection(
    ChatMessage message, {
    required VoidCallback onCopyAll,
    required ValueChanged<String>? onReply,
  });
  Future<void> transcribeAudio(ChatMessage message);
}

/// What the user can do with the messages a chat room shows: react, vote in
/// and end polls, act on a selection of messages, and open a sender's
/// profile or the images.
class ChatMessageActions extends ChangeNotifier {
  ChatMessageActions(this._parts) {
    selection.addListener(_handleSelectionChanged);
    HardwareKeyboard.instance.addHandler(_handleSelectionEscape);
  }

  final ChatRoomParts _parts;
  bool _isDisposed = false;

  String get roomId => _parts.roomId;
  String? get threadRootEventId => _parts.threadRootEventId;
  ChatMessageActionsEffects get _effects => _parts.effects;
  ChatComposer get _composer => _parts.composer;
  ChatTimeline get _timeline => _parts.timeline;
  List<ChatMessage> get _messages => _timeline.messages;
  List<RoomMember> get _roomMembers => _parts.members.members;
  ValueNotifier<int> get _timelineChanges => _parts.timelineChanges;
  void _returnToLive() => _timeline.returnToLive();
  String get _roomName => _parts.status.roomName;
  bool get _isThread => _parts.isThread;

  /// What message rows ask of the page; see [_ChatMessageRowActions].
  late final MessageRowActions rowActions = _ChatMessageRowActions(this);

  @override
  void dispose() {
    _isDisposed = true;
    HardwareKeyboard.instance.removeHandler(_handleSelectionEscape);
    selection.dispose();
    super.dispose();
  }

  void _update(VoidCallback change) {
    change();
    notifyListeners();
  }

  final MessageSelectionController selection = MessageSelectionController();

  /// The images the messages show, for the gallery to open out of.
  final GalleryThumbnails galleryThumbnails = GalleryThumbnails();

  // Bumped when bubble-visible state that is only reachable through
  // callbacks (e.g. pending reaction toggles) changes.
  int _interactionRevision = 0;
  int get interactionRevision => _interactionRevision;

  final Map<String, Set<String>> _pendingReactionToggles = {};

  final OwnDeletions ownDeletions = OwnDeletions();

  bool _isReactionTogglePending(String eventId, String key) {
    return _pendingReactionToggles[eventId]?.contains(key.trim()) ?? false;
  }

  void _toggleMessageReaction(String eventId, String key, {String? shortcode}) {
    final reactionKey = key.trim();
    if (reactionKey.isEmpty || _isReactionTogglePending(eventId, reactionKey)) {
      return;
    }

    _update(() {
      _pendingReactionToggles
          .putIfAbsent(eventId, () => <String>{})
          .add(reactionKey);
      _interactionRevision++;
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
        roomId: roomId,
        threadRootEventId: threadRootEventId,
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
    if (_isDisposed) return;
    if (_removePendingReactionToggle(eventId, reactionKey)) {
      _update(() {
        _interactionRevision++;
      });
    }
    if (error != null) {
      _effects.reportFailure(RoomFailure.reaction, error: error);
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
      _runCommand(
        () => Hub.togglePollAnswer(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
          pollEventId: pollEventId,
          answerId: answerId,
        ),
        RoomFailure.vote,
      ),
    );
  }

  Future<void> _confirmEndPoll(String pollEventId) async {
    final shouldEnd = await _effects.confirmEndPoll();
    if (_isDisposed || !shouldEnd) {
      return;
    }

    unawaited(
      _runCommand(
        () => Hub.endPoll(
          roomId,
          pollEventId,
          threadRootEventId: threadRootEventId,
        ),
        RoomFailure.endPoll,
      ),
    );
  }

  Future<void> _runCommand(
    Future<void> Function() command,
    RoomFailure failure,
  ) => runRoomCommand(_effects, command, failure, isGone: () => _isDisposed);

  /// The dialog itself sends the poll, so what was filled in survives a
  /// failure.
  Future<void> createPoll() async {
    final poll = await _effects.createPoll(
      onSend: (poll) => Hub.sendPoll(
        roomId: roomId,
        threadRootEventId: threadRootEventId,
        question: poll.question,
        answers: poll.answers,
        hideResultsUntilClosed: poll.hideResultsUntilClosed,
        maxSelections: poll.maxSelections,
      ),
    );
    if (!_isDisposed && poll != null) {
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
    await _effects.editPoll(
      poll: LiveMessagePart(
        _timelineChanges,
        () => _messages,
        message,
        (message) => message.poll,
      ),
      onSave: (draft) => Hub.editPoll(
        roomId: roomId,
        threadRootEventId: threadRootEventId,
        pollEventId: pollEventId,
        question: draft.question,
        answers: draft.answers,
        hideResultsUntilClosed: draft.hideResultsUntilClosed,
        maxSelections: draft.maxSelections,
      ),
    );
  }

  void _handleSelectionChanged() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  void _startSelection(ChatMessage message) {
    _composer.inputFocusNode.unfocus();
    selection.start(message);
  }

  /// A global handler rather than a shortcut on a focus node: closing the
  /// context menu that started selection mode restores focus elsewhere, and
  /// Escape must work no matter what is focused.
  bool _handleSelectionEscape(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape ||
        !selection.isActive ||
        _isDisposed ||
        !_effects.isOnTopRoute) {
      return false;
    }
    selection.clear();
    return true;
  }

  Future<void> copySelected() async {
    final messages = selection.selectedIn(_messages);
    await Clipboard.setData(
      ClipboardData(text: selectionClipboardText(messages)),
    );
    selection.clear();
    if (!_isDisposed) {
      _effects.showNotice(RoomNotice.messagesCopied, count: messages.length);
    }
  }

  Future<void> forwardSelected() async {
    final messages = selection.selectedIn(_messages);
    if (messages.isEmpty || !selection.canForwardAll) {
      return;
    }
    final summary = await _effects.forwardMessages(messages);
    if (_isDisposed || summary == null) {
      return;
    }
    selection.clear();
    _effects.showForwardSummary(summary);
  }

  Future<void> _deleteMessage(String eventId) {
    ownDeletions.begin([eventId]);
    return _requestDeletion(eventId);
  }

  Future<void> _confirmAndDeleteMessage(ChatMessage message) async {
    final eventId = message.eventId;
    if (eventId == null) {
      return;
    }
    final shouldDelete = await _effects.confirmDeletion();
    if (!shouldDelete || _isDisposed) {
      return;
    }
    try {
      await _deleteMessage(eventId);
    } on HubException catch (error) {
      if (!_isDisposed) {
        _effects.reportFailure(RoomFailure.deleteMessage, error: error);
      }
    }
  }

  Future<void> _requestDeletion(String eventId) async {
    try {
      await Hub.deleteMessage(
        roomId,
        eventId,
        threadRootEventId: threadRootEventId,
      );
    } on HubException {
      ownDeletions.cancel(eventId);
      rethrow;
    }
  }

  Future<void> deleteSelected() async {
    final messages = selection.selectedIn(_messages);
    if (messages.isEmpty || !selection.canDeleteAll) {
      return;
    }
    final confirmed = await _effects.confirmDeletion(count: messages.length);
    if (!confirmed || _isDisposed) {
      return;
    }
    selection.clear();
    final eventIds = [for (final message in messages) message.eventId!];
    ownDeletions.begin(eventIds);
    final failures = await countFailures(eventIds, _requestDeletion);
    if (_isDisposed) {
      return;
    }
    final total = messages.length;
    if (failures > 0) {
      _effects.reportDeletionFailures(total: total, failed: failures);
      return;
    }
    _effects.showNotice(RoomNotice.messagesDeleted, count: total);
  }

  bool _isReachedHere(String userId) =>
      _parts.directPartner?.reaches(userId) ?? false;

  void _openUserProfile(ChatMessage message) {
    _effects.openUserProfile(
      userId: message.senderId,
      displayName: message.senderName,
      avatarUrl: message.senderAvatarUrl,
      isFromDirectChat: () => _isReachedHere(message.senderId),
    );
  }

  void _openUserProfileByUserId(String userId) {
    final member = _roomMembers.where((m) => m.userId == userId).firstOrNull;
    _effects.openUserProfile(
      userId: userId,
      displayName: member?.displayName ?? userId,
      avatarUrl: member?.avatarUrl,
      isFromDirectChat: () => _isReachedHere(userId),
    );
  }

  void _openImageGallery(ChatMessage message) {
    // Opening it is asking for it, so settings that tighten later leave it.
    MediaPreviewPolicy.instance.reveal(message.id);
    final images = [
      for (final message in _messages)
        if (message.content case ImageContent(:final image, :final spoiler)
            when !isMediaSpoilerHidden(
                  messageId: message.id,
                  isSpoiler: spoiler != null,
                ) &&
                !isMediaPreviewHidden(
                  roomId: roomId,
                  messageId: message.id,
                  isOwn: message.isMe,
                ))
          GalleryImageItem.ofImage(message, image, isSpoiler: spoiler != null),
    ];
    if (images.isEmpty) {
      return;
    }

    final initialIndex = images.indexWhere(
      (image) => image.messageId == message.id,
    );
    _effects.openImageGallery(
      images,
      initialIndex: initialIndex < 0 ? 0 : initialIndex,
      thumbnails: galleryThumbnails,
    );
  }
}
