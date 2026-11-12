import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/trimmed_text.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';
import 'package:meteor/pages/chat_room/event_source_page.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_route.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/media/file_download.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/room_command.dart';
import 'package:meteor/pages/forward_message_page.dart';
import 'package:meteor/pages/user_profile_page.dart';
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
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/report_message_dialog.dart';
import 'package:meteor/widgets/route_on_top.dart';
import 'package:meteor_files/meteor_files.dart';

part 'message_menu.dart';

/// What [ChatMessageActions] need from the page whose messages they act on.
abstract interface class ChatMessageActionsHost {
  ChatComposer get composer;
  List<ChatMessage> get messages;
  ChatTimelineSource? get focusedTimeline;
  List<RoomMember> get roomMembers;
  ValueNotifier<int> get timelineChanges;
  void returnToLive();
  void handleTwoPaneTransition();
  String get roomName;
  bool get isThread;

  /// The other member of a direct chat.
  String? get directUserId;

  /// The other member while the chat is with them alone.
  DirectPartner? get directPartner;
  void openThread(String rootEventId, {bool focusComposer});
  void jumpToEvent(String eventId);
  Future<bool> fetchReplyDetails(String replyEventId);
  void finishDissolving(String messageId);
}

/// What the user can do with the messages a chat room shows: react, vote in
/// and end polls, act on a selection of messages, and open a sender's
/// profile or the images.
class ChatMessageActions extends ChangeNotifier {
  ChatMessageActions(
    this._host, {
    required this.context,
    required this.roomId,
    required this.threadRootEventId,
  }) {
    selection.addListener(_handleSelectionChanged);
    HardwareKeyboard.instance.addHandler(_handleSelectionEscape);
  }

  final ChatMessageActionsHost _host;
  final BuildContext context;
  final String roomId;
  final String? threadRootEventId;

  ChatComposer get _composer => _host.composer;
  List<ChatMessage> get _messages => _host.messages;
  ChatTimelineSource? get _focusedTimeline => _host.focusedTimeline;
  List<RoomMember> get _roomMembers => _host.roomMembers;
  ValueNotifier<int> get _timelineChanges => _host.timelineChanges;
  void _returnToLive() => _host.returnToLive();
  void _handleTwoPaneTransition() => _host.handleTwoPaneTransition();
  String get _roomName => _host.roomName;
  bool get _isThread => _host.isThread;

  /// What message rows ask of the page; see [_ChatMessageRowActions].
  late final MessageRowActions rowActions = _ChatMessageRowActions(this);

  @override
  void dispose() {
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
    if (!context.mounted) return;
    if (_removePendingReactionToggle(eventId, reactionKey)) {
      _update(() {
        _interactionRevision++;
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
      runRoomCommand(
        context,
        () => Hub.sendPollVote(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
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
    if (!context.mounted || shouldEnd != true) {
      return;
    }

    unawaited(
      runRoomCommand(
        context,
        () => Hub.endPoll(
          roomId,
          pollEventId,
          threadRootEventId: threadRootEventId,
          focusedEventId: _focusedTimeline?.focusedEventId,
        ),
        context.l10n.chatRoomEndPollFailed,
      ),
    );
  }

  /// The dialog itself sends the poll, so what was filled in survives a
  /// failure.
  Future<void> createPoll() async {
    final poll = await showCreatePollDialog(
      context,
      onSend: (poll) => Hub.sendPoll(
        roomId: roomId,
        threadRootEventId: threadRootEventId,
        question: poll.question,
        answers: poll.answers,
        hideResultsUntilClosed: poll.hideResultsUntilClosed,
        maxSelections: poll.maxSelections,
      ),
    );
    if (context.mounted && poll != null) {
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
      poll: LiveMessagePart(
        _timelineChanges,
        () => _messages,
        message,
        (message) => message.poll,
      ),
      onSave: (draft) => Hub.editPoll(
        roomId: roomId,
        threadRootEventId: threadRootEventId,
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
    if (context.mounted) {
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
        !context.mounted ||
        !isRouteOnTop(context)) {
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
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.l10n.chatRoomMessagesCopied(messages.length)),
        ),
      );
    }
  }

  Future<void> forwardSelected() async {
    final messages = selection.selectedIn(_messages);
    if (messages.isEmpty || !selection.canForwardAll) {
      return;
    }
    final summary = await showForwardMessagePage(
      context,
      sourceRoomId: roomId,
      sourceThreadRootEventId: threadRootEventId,
      sourceFocusedEventId: _focusedTimeline?.focusedEventId,
      messages: messages,
    );
    if (!context.mounted || summary == null) {
      return;
    }
    selection.clear();
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(summary)));
  }

  Future<void> _deleteMessage(String eventId) {
    ownDeletions.begin([eventId]);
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
      builder: (dialogContext) => const DeleteMessageDialog(),
    );
    if (shouldDelete != true || !context.mounted) {
      return;
    }
    try {
      await _deleteMessage(eventId);
    } on HubException catch (error) {
      if (context.mounted) {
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
        roomId,
        eventId,
        threadRootEventId: threadRootEventId,
        focusedEventId: focusedEventId,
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
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => DeleteMessageDialog(count: messages.length),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
    selection.clear();
    final eventIds = [for (final message in messages) message.eventId!];
    ownDeletions.begin(eventIds);
    final focusedEventId = _focusedTimeline?.focusedEventId;
    final failures = await countFailures(
      eventIds,
      (eventId) => _requestDeletion(eventId, focusedEventId: focusedEventId),
    );
    if (!context.mounted) {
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

  bool _isReachedHere(String userId) =>
      _host.directPartner?.reaches(userId) ?? false;

  void _openUserProfile(ChatMessage message) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: message.senderId,
          displayName: message.senderName,
          avatarUrl: message.senderAvatarUrl,
          sourceRoomId: roomId,
          fromDirectChat: _isReachedHere(message.senderId),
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
          sourceRoomId: roomId,
          fromDirectChat: _isReachedHere(userId),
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
    unawaited(
      // Media fills the window, not the detail pane the room may be in.
      Navigator.of(context, rootNavigator: true)
          .push(
            GalleryRoute<void>(
              motion: Motion.of(context),
              thumbnails: galleryThumbnails,
              builder: (context) => ImageGalleryPage(
                roomId: roomId,
                images: images,
                initialIndex: initialIndex < 0 ? 0 : initialIndex,
                onSaveEditedImage: (bytes) =>
                    saveEditedGalleryImage(context, bytes),
              ),
            ),
          )
          .then((_) {
            if (context.mounted) {
              _handleTwoPaneTransition();
            }
          }),
    );
  }
}
