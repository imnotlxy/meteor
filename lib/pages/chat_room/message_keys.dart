import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';

/// Keyboard access to the timeline from the composer: ↑ in an empty composer
/// edits the user's last message, and Ctrl+↑/↓ (⌘ on Apple platforms) reply
/// to the previous or next message, as in Telegram Desktop.
///
/// The reply is an ordinary one, so Enter sends it and Esc cancels it. Each
/// move scrolls the new reply target into view and flashes its row with the
/// jump highlight; focus stays in the composer throughout.
class MessageKeys {
  MessageKeys({
    required this.context,
    required this._composer,
    required this._voiceRecorder,
    required this._timeline,
    required this._canFocusComposer,
  });

  final BuildContext context;
  final ChatComposer _composer;
  final VoiceRecorder _voiceRecorder;
  final ChatTimeline _timeline;
  final bool Function() _canFocusComposer;

  /// The reply target that Ctrl+↑ moved past the oldest loaded message, to
  /// move on from once older messages arrive.
  String? _replyMoveAwaitsOlderThan;

  static bool _canReplyTo(ChatMessage message) =>
      !message.isSystem && message.eventId != null;

  bool get canMoveReplyTarget =>
      _canFocusComposer() &&
      !_timeline.isLoading &&
      _composer.editingMessage == null &&
      !_composer.isShowingPendingEdit &&
      !_voiceRecorder.isRecording &&
      _voiceRecorder.pending == null;

  /// ↑ in an empty composer: edits the newest message of the user's that
  /// can still be edited, unless the composer is busy replying, editing or
  /// holding a voice message.
  bool editLastOwnMessage() {
    if (_composer.replyingToMessage != null ||
        _composer.editingMessage != null ||
        _composer.isShowingPendingEdit ||
        _voiceRecorder.isRecording ||
        _voiceRecorder.pending != null) {
      return false;
    }
    final message = _timeline.messages
        .where(
          (message) =>
              message.isMe && message.canEdit && message.eventId != null,
        )
        .lastOrNull;
    if (message == null) {
      return false;
    }
    _composer.edit(message);
    return true;
  }

  /// Replies to the message above or below the one replied to, starting at
  /// the newest; below the newest message the reply is dropped.
  void moveReplyTarget({required bool older}) {
    if (!canMoveReplyTarget) {
      return;
    }
    _replyMoveAwaitsOlderThan = null;
    final targetEventId = _composer.replyingToMessage?.eventId;
    final targetIndex = targetEventId == null
        ? -1
        : _timeline.messages.indexWhere(
            (message) => message.eventId == targetEventId,
          );
    if (targetIndex < 0) {
      if (older) {
        _replyToNearest(from: _timeline.messages.length - 1, older: true);
      }
      return;
    }
    if (_replyToNearest(from: targetIndex + (older ? -1 : 1), older: older)) {
      return;
    }
    if (!older) {
      _composer.cancelReply();
    } else if (_timeline.pagination.hasMorePreviousMessages) {
      _replyMoveAwaitsOlderThan = targetEventId;
      _timeline.pagination.requestPreviousMessages();
    }
  }

  /// Replies to the first message from [from] on in the given direction that
  /// can be replied to; false when there is none.
  bool _replyToNearest({required int from, required bool older}) {
    final step = older ? -1 : 1;
    for (
      var index = from;
      index >= 0 && index < _timeline.messages.length;
      index += step
    ) {
      final message = _timeline.messages[index];
      if (_canReplyTo(message)) {
        _moveReplyTo(message);
        return true;
      }
    }
    return false;
  }

  void _moveReplyTo(ChatMessage message) {
    _replyMoveAwaitsOlderThan = null;
    _composer.replyTo(message);
    _timeline.messageListKey.currentState?.flashMessage(message.id);
    // Scrolled once the reply preview took its room above the composer.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted) {
        unawaited(
          _timeline.messageListKey.currentState?.bringMessageIntoView(
            message.id,
          ),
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
  void continueReplyMoveWith(List<ChatMessage> messages) {
    final anchorEventId = _replyMoveAwaitsOlderThan;
    if (anchorEventId == null) {
      return;
    }
    final index = messages.indexWhere(
      (message) => message.eventId == anchorEventId,
    );
    if (index < 0 || _composer.replyingToMessage?.eventId != anchorEventId) {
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
      if (context.mounted &&
          _composer.replyingToMessage?.eventId == anchorEventId) {
        _moveReplyTo(older);
      }
    });
  }

  /// Older messages are no longer coming, so a move waiting for them ends.
  /// A failure only counts once no load is running, since the failure of an
  /// earlier load is still reported while its retry starts.
  void continueReplyMoveWithPagination() {
    if (_replyMoveAwaitsOlderThan != null &&
        (!_timeline.pagination.hasMorePreviousMessages ||
            (_timeline.pagination.hasPreviousMessagesLoadFailed &&
                !_timeline.pagination.isLoadingPreviousMessages))) {
      _replyMoveAwaitsOlderThan = null;
    }
  }
}
