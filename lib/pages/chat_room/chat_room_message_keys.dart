part of 'chat_room_page.dart';

/// Keyboard access to the timeline from the composer: ↑ in an empty composer
/// edits the user's last message, and Ctrl+↑/↓ (⌘ on Apple platforms) reply
/// to the previous or next message, as in Telegram Desktop.
///
/// The reply is an ordinary one, so Enter sends it and Esc cancels it. Each
/// move scrolls the new reply target into view and flashes its row with the
/// jump highlight; focus stays in the composer throughout.
mixin _ChatRoomMessageKeys
    on State<ChatRoomPage>, _ChatRoomComposer, _ChatRoomTimelineView {
  /// The reply target that Ctrl+↑ moved past the oldest loaded message, to
  /// move on from once older messages arrive.
  String? _replyMoveAwaitsOlderThan;

  bool get _canFocusComposer;

  static bool _canReplyTo(ChatMessage message) =>
      !message.isSystem && message.eventId != null;

  bool get _canMoveReplyTarget =>
      _canFocusComposer &&
      !_isLoading &&
      _editingMessage == null &&
      !_isShowingPendingEdit &&
      !_isRecordingVoice &&
      _pendingVoiceRecording == null;

  /// ↑ in an empty composer: edits the newest message of the user's that
  /// can still be edited, unless the composer is busy replying, editing or
  /// holding a voice message.
  bool _editLastOwnMessage() {
    if (_replyingToMessage != null ||
        _editingMessage != null ||
        _isShowingPendingEdit ||
        _isRecordingVoice ||
        _pendingVoiceRecording != null) {
      return false;
    }
    final message = _messages
        .where(
          (message) =>
              message.isMe && message.canEdit && message.eventId != null,
        )
        .lastOrNull;
    if (message == null) {
      return false;
    }
    _editMessage(message);
    return true;
  }

  /// Replies to the message above or below the one replied to, starting at
  /// the newest; below the newest message the reply is dropped.
  void _moveReplyTarget({required bool older}) {
    if (!_canMoveReplyTarget) {
      return;
    }
    _replyMoveAwaitsOlderThan = null;
    final targetEventId = _replyingToMessage?.eventId;
    final targetIndex = targetEventId == null
        ? -1
        : _messages.indexWhere((message) => message.eventId == targetEventId);
    if (targetIndex < 0) {
      if (older) {
        _replyToNearest(from: _messages.length - 1, older: true);
      }
      return;
    }
    if (_replyToNearest(from: targetIndex + (older ? -1 : 1), older: older)) {
      return;
    }
    if (!older) {
      _cancelReply();
    } else if (_pagination.hasMorePreviousMessages) {
      _replyMoveAwaitsOlderThan = targetEventId;
      _pagination.requestPreviousMessages();
    }
  }

  /// Replies to the first message from [from] on in the given direction that
  /// can be replied to; false when there is none.
  bool _replyToNearest({required int from, required bool older}) {
    final step = older ? -1 : 1;
    for (
      var index = from;
      index >= 0 && index < _messages.length;
      index += step
    ) {
      final message = _messages[index];
      if (_canReplyTo(message)) {
        _moveReplyTo(message);
        return true;
      }
    }
    return false;
  }

  void _moveReplyTo(ChatMessage message) {
    _replyMoveAwaitsOlderThan = null;
    _replyToMessage(message);
    _messageListKey.currentState?.jumpHighlight.flash(message.id);
    // Scrolled once the reply preview took its room above the composer.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(
          _messageListKey.currentState?.bringMessageIntoView(message.id),
        );
      }
    });
    final l10n = context.l10n;
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        l10n.chatRoomReplyTargetAnnouncement(
          message.senderName,
          message.previewText(l10n),
        ),
        Directionality.of(context),
      ),
    );
  }

  /// Follows a new list of messages: older messages that a move past the
  /// oldest loaded one waited for continue it, unless the reply changed in
  /// the meantime.
  @override
  void _continueReplyMoveWith(List<ChatMessage> messages) {
    final anchorEventId = _replyMoveAwaitsOlderThan;
    if (anchorEventId == null) {
      return;
    }
    final index = messages.indexWhere(
      (message) => message.eventId == anchorEventId,
    );
    if (index < 0 || _replyingToMessage?.eventId != anchorEventId) {
      _replyMoveAwaitsOlderThan = null;
      return;
    }
    final older = messages.take(index).where(_canReplyTo).lastOrNull;
    if (older == null) {
      return;
    }
    _replyMoveAwaitsOlderThan = null;
    // Moved once the list shows the new rows, so it can scroll to it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _replyingToMessage?.eventId == anchorEventId) {
        _moveReplyTo(older);
      }
    });
  }

  /// Older messages are no longer coming, so a move waiting for them ends.
  /// A failure only counts once no load is running, since the failure of an
  /// earlier load is still reported while its retry starts.
  @override
  void _continueReplyMoveWithPagination() {
    if (_replyMoveAwaitsOlderThan != null &&
        (!_pagination.hasMorePreviousMessages ||
            (_pagination.hasPreviousMessagesLoadFailed &&
                !_pagination.isLoadingPreviousMessages))) {
      _replyMoveAwaitsOlderThan = null;
    }
  }
}
